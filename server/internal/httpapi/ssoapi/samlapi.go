package ssoapi

import (
	"net/http"
	"net/url"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/sso"
)

// maxACSBytes bounds the identity provider's POST to the assertion consumer
// service; assertions with many groups are large.
const maxACSBytes = 1 << 20

func (a *API) registerSAML(mux *http.ServeMux) {
	h := httpapi.Handle
	mux.Handle("GET "+sso.SAMLMetadataPath, http.HandlerFunc(a.samlMetadata))
	mux.Handle("GET /api/v1/auth/saml/{id}/start", http.HandlerFunc(a.samlStart))
	// The identity provider's browser POSTs here from its own site: the
	// flow cookie, the signature and InResponseTo protect it, not CSRF.
	mux.Handle("POST "+sso.SAMLACSPath, http.HandlerFunc(a.samlACS))
	mux.Handle("POST "+sso.SAMLSLOPath, http.HandlerFunc(a.samlSLO))
	mux.Handle("GET "+sso.SAMLSLOPath, http.HandlerFunc(a.samlSLO))

	settings := func(pattern string, hf httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(h(func(w http.ResponseWriter, r *http.Request) error {
			if !httpapi.Can(r, rbac.PermSettingsManage, rbac.Resource{}) {
				return apperr.Forbidden()
			}
			return hf(w, r)
		})))
	}
	settings("GET /api/v1/settings/sso/saml", a.samlProviders)
	settings("POST /api/v1/settings/sso/saml/metadata", a.samlFetchMetadata)
	settings("POST /api/v1/settings/sso/saml/providers", a.samlCreate)
	settings("PUT /api/v1/settings/sso/saml/providers/{id}", a.samlUpdate)
	settings("DELETE /api/v1/settings/sso/saml/providers/{id}", a.samlRemove)
	settings("POST /api/v1/settings/sso/saml/providers/{id}/test", a.samlTest)
}

func (a *API) samlCookieName() string {
	if a.sessions.Secure() {
		return "__Host-easyrmm_saml"
	}
	return "easyrmm_saml"
}

// setSAMLFlow keeps the sealed flow until the identity provider POSTs the
// assertion. That POST is cross-site, which only SameSite=None cookies
// reach; None needs Secure, so plain-HTTP development falls back to Lax
// (the assertion POST then cannot carry it).
func (a *API) setSAMLFlow(w http.ResponseWriter, value string, maxAge int) {
	site := http.SameSiteLaxMode
	if a.sessions.Secure() {
		site = http.SameSiteNoneMode
	}
	http.SetCookie(w, &http.Cookie{ //nolint:gosec // Secure is false only in the explicit plain-HTTP development mode
		Name: a.samlCookieName(), Value: value, Path: "/", MaxAge: maxAge,
		Secure: a.sessions.Secure(), HttpOnly: true, SameSite: site,
	})
}

func (a *API) samlMetadata(w http.ResponseWriter, r *http.Request) {
	data, err := a.svc.SAMLMetadataAt((&url.URL{Scheme: a.public.Scheme, Host: r.Host}).String())
	if err != nil {
		httpapi.WriteError(w, r, err)
		return
	}
	w.Header().Set("Content-Type", "application/samlmetadata+xml; charset=utf-8")
	w.Header().Set("Content-Disposition", `inline; filename="easyrmm-saml-metadata.xml"`)
	_, _ = w.Write(data)
}

func (a *API) samlStart(w http.ResponseWriter, r *http.Request) {
	id, err := httpapi.PathID(r)
	if err != nil {
		failed(w, r, &sso.Failure{Code: sso.FailUnavailable})
		return
	}
	returnTo := sso.SafeReturn(r.URL.Query().Get("returnTo"))
	// The assertion comes back to the name the request names, and the flow
	// cookie must be there: a sign-in starts at a name the provider has accepted
	// (ADR-0061), or at the name being tested (?test=1, an administrator's
	// "Test at" link). The redirect is rebuilt from the parsed id and return
	// path, never copied from the request.
	here := (&url.URL{Scheme: a.public.Scheme, Host: r.Host}).String()
	at := here
	if r.URL.Query().Get("test") != "1" {
		if at, err = a.svc.SAMLStartAt(r.Context(), id, here); err != nil {
			failed(w, r, err)
			return
		}
	}
	if at != here {
		u, perr := url.Parse(at)
		if perr != nil || u.Scheme != a.public.Scheme || u.Host == "" {
			failed(w, r, &sso.Failure{Code: sso.FailUnavailable})
			return
		}
		u.Path = "/api/v1/auth/saml/" + id.String() + "/start"
		u.RawQuery = ""
		if returnTo != "/" {
			u.RawQuery = url.Values{"returnTo": {returnTo}}.Encode()
		}
		http.Redirect(w, r, u.String(), http.StatusSeeOther) //nolint:gosec // G710: a console name this server records, a parsed UUID and SafeReturn's path
		return
	}
	target, sealed, err := a.svc.StartSAMLAt(r.Context(), id, returnTo, here)
	if err != nil {
		failed(w, r, err)
		return
	}
	a.setSAMLFlow(w, sealed, int(sso.FlowTTL/time.Second))
	w.Header().Set("Cache-Control", "no-store")
	http.Redirect(w, r, target, http.StatusSeeOther) //nolint:gosec // G710: the sign-on URL of a provider a super administrator set up
}

func (a *API) samlACS(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, maxACSBytes)
	in := sso.SAMLCallbackInput{Request: r}
	if c, err := r.Cookie(a.samlCookieName()); err == nil {
		in.Sealed = c.Value
	}
	// The flow is used once, whatever happens next.
	a.setSAMLFlow(w, "", -1)
	if err := r.ParseForm(); err != nil {
		failed(w, r, &sso.Failure{Code: sso.FailProvider})
		return
	}
	res, err := a.svc.SAMLCallback(r.Context(), in, httpapi.Meta(r))
	if err != nil {
		failed(w, r, err)
		return
	}
	a.sessions.SetCookie(w, res.Token, res.Session.ExpiresAt)
	v := url.Values{}
	if res.ReturnTo != "/" {
		v.Set("returnTo", res.ReturnTo)
	}
	toLogin(w, r, v)
}

// samlSLO is a stub: EasyRMM does not act on identity-provider-initiated
// logout. It answers with the sign-in page, and sessions end in EasyRMM.
func (a *API) samlSLO(w http.ResponseWriter, r *http.Request) {
	toLogin(w, r, nil)
}

func (a *API) samlProviders(w http.ResponseWriter, r *http.Request) error {
	list, err := a.svc.SAMLProviders(r.Context())
	if err != nil {
		return err
	}
	var names map[uuid.UUID][]sso.SAMLNameStatus
	if a.names != nil {
		if names, err = a.svc.SAMLNames(r.Context(), a.names(r.Context())); err != nil {
			return err
		}
	}
	type withNames struct {
		sso.SAMLProvider
		Names []sso.SAMLNameStatus `json:"names"`
	}
	out := make([]withNames, 0, len(list))
	for _, p := range list {
		n := names[p.ID]
		if n == nil {
			n = []sso.SAMLNameStatus{}
		}
		out = append(out, withNames{p, n})
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{
		"entityId": a.svc.SAMLEntityID(), "acsUrl": a.svc.SAMLACSURL(), "metadataUrl": a.svc.SAMLEntityID(), "providers": out,
	})
	return nil
}

func (a *API) samlFetchMetadata(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		URL string `json:"url"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	md, err := a.svc.FetchIDPMetadata(r.Context(), in.URL)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, md)
	return nil
}

func (a *API) samlCreate(w http.ResponseWriter, r *http.Request) error {
	var in sso.SAMLProviderInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	p, err := a.svc.CreateSAMLProvider(r.Context(), httpapi.Actor(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, p)
	return nil
}

func (a *API) samlUpdate(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in sso.SAMLProviderInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	p, err := a.svc.UpdateSAMLProvider(r.Context(), httpapi.Actor(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, p)
	return nil
}

func (a *API) samlRemove(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteSAMLProvider(r.Context(), httpapi.Actor(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) samlTest(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	res, err := a.svc.TestSAMLProvider(r.Context(), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, res)
	return nil
}
