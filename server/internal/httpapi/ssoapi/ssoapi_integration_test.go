//go:build integration

package ssoapi

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"html"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"net/url"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/crewjam/saml"
	"github.com/crewjam/saml/samlsp"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/sso"
	"github.com/paulmataruso/easyrmm/server/internal/sso/ssotest"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// The real single sign-on service on a real database and a real Dex, behind the real routes.
type apiRig struct {
	t        *testing.T
	db       *database.DB
	svc      *sso.Service
	auth     *auth.Service
	dex      ssotest.Settings
	mux      *http.ServeMux
	identity *httpapi.Identity // who the session middleware says is signed in; nil for nobody
	public   *url.URL
}

func newAPIRig(t *testing.T) *apiRig {
	t.Helper()
	dex := ssotest.Get(t)
	inst := testdb.New(t)
	key := make([]byte, secrets.KeySize)
	_, _ = rand.Read(key)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: key})
	if err != nil {
		t.Fatal(err)
	}
	log := audit.New(inst.DB, nil)
	cfg := auth.DefaultConfig()
	cfg.PublicURL = dex.PublicURL
	a := auth.NewService(inst.DB, log, auth.NewHasher(auth.Argon2Params{MemoryKiB: 8 * 1024, Iterations: 1, Parallelism: 1, SaltLen: 16, KeyLen: 32}, 4), sealer, nil, cfg)
	pub, _ := url.Parse(dex.PublicURL)
	svc := sso.New(inst.DB, log, sealer, a, pub)
	sessions, err := httpapi.NewSessions(nil, key, []string{dex.PublicURL}, false)
	if err != nil {
		t.Fatal(err)
	}
	r := &apiRig{t: t, db: inst.DB, svc: svc, auth: a, dex: dex, public: pub}
	inner := http.NewServeMux()
	New(svc, sessions, pub).Register(inner)
	r.mux = http.NewServeMux()
	r.mux.HandleFunc("/", func(w http.ResponseWriter, req *http.Request) {
		if r.identity != nil {
			req = req.WithContext(httpapi.WithTestIdentity(req.Context(), r.identity))
		}
		inner.ServeHTTP(w, req)
	})
	return r
}

func (r *apiRig) exec(sql string, args ...any) {
	r.t.Helper()
	if err := r.db.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(context.Background(), sql, args...)
		return err
	}); err != nil {
		r.t.Fatal(err)
	}
}

func (r *apiRig) user(email string) uuid.UUID {
	r.t.Helper()
	var id uuid.UUID
	if err := r.db.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(context.Background(), `INSERT INTO users (email, display_name) VALUES ($1, 'Test') RETURNING id`, email).Scan(&id)
	}); err != nil {
		r.t.Fatal(err)
	}
	return id
}

// as signs the next requests in as a user holding role (a super administrator can manage settings).
func (r *apiRig) as(userID uuid.UUID, role rbac.Role, session *auth.Session) {
	r.t.Helper()
	p, err := rbac.NewPrincipal(userID, []rbac.Assignment{{Role: role}})
	if role != rbac.RoleSuperAdmin {
		p, err = rbac.NewPrincipal(userID, []rbac.Assignment{{Role: role, OrganizationID: uuid.New()}})
	}
	if err != nil {
		r.t.Fatal(err)
	}
	if session == nil {
		session = &auth.Session{State: auth.StateActive, ID: uuid.New(), UserID: userID}
	}
	r.identity = &httpapi.Identity{User: &auth.User{ID: userID, Email: "who@sso.test", Status: "active"}, Session: session, Principal: p, Scope: auth.DataScope(p)}
}

type call struct {
	method, path string
	host         string
	body         any
	form         url.Values
	cookies      []*http.Cookie
}

func (r *apiRig) do(c call) *httptest.ResponseRecorder {
	r.t.Helper()
	var rd io.Reader
	switch {
	case c.body != nil:
		raw, _ := json.Marshal(c.body)
		rd = bytes.NewReader(raw)
	case c.form != nil:
		rd = strings.NewReader(c.form.Encode())
	}
	req := httptest.NewRequest(c.method, c.path, rd)
	req.Host = c.host
	if req.Host == "" || req.Host == "example.com" {
		req.Host = r.public.Host
	}
	switch {
	case c.body != nil:
		req.Header.Set("Content-Type", "application/json")
	case c.form != nil:
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	}
	for _, ck := range c.cookies {
		req.AddCookie(ck)
	}
	w := httptest.NewRecorder()
	r.mux.ServeHTTP(w, req)
	return w
}

func cookieOf(w *httptest.ResponseRecorder, name string) *http.Cookie {
	for _, c := range w.Result().Cookies() {
		if c.Name == name {
			return c
		}
	}
	return nil
}

func location(w *httptest.ResponseRecorder) string { return w.Header().Get("Location") }

func (r *apiRig) oidcProvider(mutate func(*sso.ProviderInput)) sso.Provider {
	r.t.Helper()
	in := sso.ProviderInput{Name: "Dex", Issuer: r.dex.Issuer, ClientID: r.dex.ClientID, ClientSecret: r.dex.ClientSecret, AllowedDomains: []string{"sso.test"}, Enabled: true}
	if mutate != nil {
		mutate(&in)
	}
	p, err := r.svc.CreateProvider(context.Background(), audit.Actor{Type: audit.ActorUser, ID: uuid.New(), Label: "admin"}, in)
	if err != nil {
		r.t.Fatal(err)
	}
	return p
}

// signIn goes the whole way through the routes: start, Dex's form, callback. It returns the callback's answer.
func (r *apiRig) signIn(p sso.Provider, email string) *httptest.ResponseRecorder {
	r.t.Helper()
	start := r.do(call{method: "GET", path: "/api/v1/auth/sso/" + p.ID.String() + "/start?returnTo=/devices"})
	if start.Code != http.StatusSeeOther {
		r.t.Fatalf("start: %d %s", start.Code, start.Body)
	}
	back := r.dex.SignIn(r.t, location(start), email).Query()
	return r.do(call{method: "GET", path: "/api/v1/auth/sso/callback?" + url.Values{"state": {back.Get("state")}, "code": {back.Get("code")}}.Encode(),
		cookies: []*http.Cookie{cookieOf(start, "easyrmm_sso")}})
}

func TestOIDCRoutes(t *testing.T) {
	r := newAPIRig(t)
	alex := r.user(ssotest.Alex)
	r.user(ssotest.Sam)
	p := r.oidcProvider(func(in *sso.ProviderInput) { in.TrustMFA = true })

	t.Run("the sign-in page's buttons", func(t *testing.T) {
		w := r.do(call{method: "GET", path: "/api/v1/auth/sso"})
		if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), p.ID.String()) {
			t.Fatalf("%d %s", w.Code, w.Body)
		}
	})

	t.Run("start", func(t *testing.T) {
		// On another host the browser is sent to the public one first, so the flow cookie is set where Dex sends it back.
		w := r.do(call{method: "GET", path: "/api/v1/auth/sso/" + p.ID.String() + "/start?returnTo=/devices%3Fa%3D1", host: "elsewhere.test"})
		if w.Code != http.StatusSeeOther || !strings.HasPrefix(location(w), r.public.String()+"/api/v1/auth/sso/"+p.ID.String()+"/start?returnTo=") {
			t.Errorf("another host: %d %s", w.Code, location(w))
		}
		w = r.do(call{method: "GET", path: "/api/v1/auth/sso/" + p.ID.String() + "/start", host: "elsewhere.test"})
		if location(w) != r.public.String()+"/api/v1/auth/sso/"+p.ID.String()+"/start" {
			t.Errorf("another host, no return path: %s", location(w))
		}
		w = r.do(call{method: "GET", path: "/api/v1/auth/sso/" + p.ID.String() + "/start"})
		c := cookieOf(w, "easyrmm_sso")
		if w.Code != http.StatusSeeOther || !strings.HasPrefix(location(w), r.dex.Issuer+"/auth?") || c == nil || !c.HttpOnly || c.MaxAge <= 0 || w.Header().Get("Cache-Control") != "no-store" {
			t.Errorf("start: %d %s %+v", w.Code, location(w), c)
		}
		for _, id := range []string{"not-an-id", uuid.NewString()} {
			if w := r.do(call{method: "GET", path: "/api/v1/auth/sso/" + id + "/start"}); location(w) != "/login?sso_error=unavailable" {
				t.Errorf("start %s: %d %s", id, w.Code, location(w))
			}
		}
	})

	var sess *auth.Session
	t.Run("the whole sign-in", func(t *testing.T) {
		w := r.signIn(p, ssotest.Alex)
		session := cookieOf(w, "easyrmm_session")
		if w.Code != http.StatusSeeOther || location(w) != "/login?returnTo=%2Fdevices" || session == nil || !session.HttpOnly {
			t.Fatalf("callback: %d %s %+v", w.Code, location(w), session)
		}
		if c := cookieOf(w, "easyrmm_sso"); c == nil || c.MaxAge >= 0 {
			t.Errorf("the flow cookie is not cleared: %+v", c)
		}
		var err error
		if sess, _, err = r.auth.Authenticate(context.Background(), session.Value); err != nil || sess.UserID != alex {
			t.Fatalf("the session: %+v %v", sess, err)
		}
		// A sign-in that returns to the console's front page says nothing of it.
		start := r.do(call{method: "GET", path: "/api/v1/auth/sso/" + p.ID.String() + "/start"})
		back := r.dex.SignIn(t, location(start), ssotest.Alex).Query()
		w = r.do(call{method: "GET", path: "/api/v1/auth/sso/callback?" + url.Values{"state": {back.Get("state")}, "code": {back.Get("code")}}.Encode(), cookies: []*http.Cookie{cookieOf(start, "easyrmm_sso")}})
		if location(w) != "/login" {
			t.Errorf("no return path: %s", location(w))
		}
	})

	t.Run("a callback that is refused", func(t *testing.T) {
		for _, tc := range []struct{ name, query, want string }{
			{"no flow", "state=x&code=y", "/login?sso_error=expired"},
			{"the provider's error", "state=x&error=access_denied&error_description=no", "/login?sso_error=expired"},
		} {
			if w := r.do(call{method: "GET", path: "/api/v1/auth/sso/callback?" + tc.query}); location(w) != tc.want {
				t.Errorf("%s: %s", tc.name, location(w))
			}
		}
		// A flow that fails for a reason that is not the person's: an account that is not there.
		if w := r.signIn(p, ssotest.Nobody); location(w) != "/login?sso_error=no_account" {
			t.Errorf("no account: %s", location(w))
		}
	})

	t.Run("a second factor again, through the provider", func(t *testing.T) {
		r.as(alex, rbac.RoleSuperAdmin, sess)
		w := r.do(call{method: "POST", path: "/api/v1/auth/step-up/oidc/begin", body: map[string]string{"returnTo": "/settings?tab=audit"}})
		var out struct{ AuthURL string }
		if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil || w.Code != http.StatusOK || !strings.HasPrefix(out.AuthURL, r.dex.Issuer) {
			t.Fatalf("begin: %d %s", w.Code, w.Body)
		}
		back := r.dex.SignIn(t, out.AuthURL, ssotest.Alex).Query()
		w = r.do(call{method: "GET", path: "/api/v1/auth/sso/callback?" + url.Values{"state": {back.Get("state")}, "code": {back.Get("code")}}.Encode()})
		if w.Code != http.StatusSeeOther || location(w) != r.public.String()+"/settings?stepup=done&tab=audit" {
			t.Errorf("done: %d %s", w.Code, location(w))
		}
		// Another person at the provider does not pass, and the page is told why.
		w = r.do(call{method: "POST", path: "/api/v1/auth/step-up/oidc/begin", body: map[string]string{}})
		_ = json.Unmarshal(w.Body.Bytes(), &out)
		back = r.dex.SignIn(t, out.AuthURL, ssotest.Sam).Query()
		w = r.do(call{method: "GET", path: "/api/v1/auth/sso/callback?" + url.Values{"state": {back.Get("state")}, "code": {back.Get("code")}}.Encode()})
		if location(w) != r.public.String()+"/?reason=identity&stepup=failed" {
			t.Errorf("failed: %s", location(w))
		}
		// A step-up that is not there fails without a reason.
		if u, _ := url.Parse(location(do1(r, "GET", "/api/v1/auth/sso/callback?state=gone&code=x"))); u.Query().Get("stepup") != "" {
			t.Errorf("a callback with no step-up behind it is a sign-in: %s", u)
		}
		if w := r.do(call{method: "POST", path: "/api/v1/auth/step-up/oidc/begin", body: map[string]any{"bogus": 1}}); w.Code != http.StatusUnprocessableEntity {
			t.Errorf("a body that is not one: %d", w.Code)
		}

		// A session that did not sign in through the provider has nothing to repeat there.
		r.as(alex, rbac.RoleSuperAdmin, nil)
		if w := r.do(call{method: "POST", path: "/api/v1/auth/step-up/oidc/begin", body: map[string]string{}}); w.Code != http.StatusConflict || !strings.Contains(w.Body.String(), "no_second_factor") {
			t.Errorf("no provider: %d %s", w.Code, w.Body)
		}
		// A provider that cannot be reached.
		r.as(alex, rbac.RoleSuperAdmin, sess)
		r.exec(`UPDATE identity_providers SET issuer = 'http://127.0.0.1:9/gone', updated_at = now() WHERE id = $1`, p.ID)
		if w := r.do(call{method: "POST", path: "/api/v1/auth/step-up/oidc/begin", body: map[string]string{}}); w.Code != http.StatusBadGateway {
			t.Errorf("unreachable: %d %s", w.Code, w.Body)
		}
		r.exec(`UPDATE identity_providers SET issuer = $2, updated_at = now() WHERE id = $1`, p.ID, r.dex.Issuer)
	})

	t.Run("a person's linked identities", func(t *testing.T) {
		r.as(alex, rbac.RoleReadOnly, sess)
		w := r.do(call{method: "GET", path: "/api/v1/auth/identities"})
		if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), p.ID.String()) {
			t.Fatalf("list: %d %s", w.Code, w.Body)
		}
		if w := r.do(call{method: "DELETE", path: "/api/v1/auth/identities/not-an-id"}); w.Code != http.StatusNotFound {
			t.Errorf("a bad id: %d", w.Code)
		}
		if w := r.do(call{method: "DELETE", path: "/api/v1/auth/identities/" + uuid.NewString()}); w.Code != http.StatusNotFound {
			t.Errorf("one that is not linked: %d", w.Code)
		}
		if w := r.do(call{method: "DELETE", path: "/api/v1/auth/identities/" + p.ID.String()}); w.Code != http.StatusNoContent {
			t.Errorf("unlink: %d %s", w.Code, w.Body)
		}
	})

	t.Run("the providers' settings", func(t *testing.T) {
		// Only someone who manages settings.
		r.as(alex, rbac.RoleTechnician, nil)
		for _, c := range []call{
			{method: "GET", path: "/api/v1/settings/sso"},
			{method: "POST", path: "/api/v1/settings/sso/providers", body: map[string]any{}},
			{method: "PUT", path: "/api/v1/settings/sso/providers/" + p.ID.String(), body: map[string]any{}},
			{method: "DELETE", path: "/api/v1/settings/sso/providers/" + p.ID.String()},
		} {
			if w := r.do(c); w.Code != http.StatusForbidden {
				t.Errorf("%s %s as a technician: %d", c.method, c.path, w.Code)
			}
		}
		r.as(alex, rbac.RoleSuperAdmin, nil)
		w := r.do(call{method: "GET", path: "/api/v1/settings/sso"})
		if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), "redirectUri") || !strings.Contains(w.Body.String(), "Dex") {
			t.Fatalf("list: %d %s", w.Code, w.Body)
		}
		in := map[string]any{"name": "Second", "issuer": r.dex.Issuer, "clientId": r.dex.ClientID, "clientSecret": r.dex.ClientSecret, "allowedDomains": []string{"sso.test"}, "enabled": true}
		w = r.do(call{method: "POST", path: "/api/v1/settings/sso/providers", body: in})
		var made sso.Provider
		if err := json.Unmarshal(w.Body.Bytes(), &made); err != nil || w.Code != http.StatusCreated || made.Name != "Second" {
			t.Fatalf("create: %d %s", w.Code, w.Body)
		}
		if w := r.do(call{method: "POST", path: "/api/v1/settings/sso/providers", body: map[string]any{"bogus": 1}}); w.Code != http.StatusUnprocessableEntity {
			t.Errorf("create with an unknown field: %d", w.Code)
		}
		in["name"] = "Renamed"
		if w := r.do(call{method: "PUT", path: "/api/v1/settings/sso/providers/" + made.ID.String(), body: in}); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), "Renamed") {
			t.Errorf("update: %d %s", w.Code, w.Body)
		}
		for _, id := range []string{"bad", uuid.NewString()} {
			if w := r.do(call{method: "PUT", path: "/api/v1/settings/sso/providers/" + id, body: in}); w.Code != http.StatusNotFound {
				t.Errorf("update %s: %d", id, w.Code)
			}
			if w := r.do(call{method: "DELETE", path: "/api/v1/settings/sso/providers/" + id}); w.Code != http.StatusNotFound {
				t.Errorf("delete %s: %d", id, w.Code)
			}
		}
		if w := r.do(call{method: "PUT", path: "/api/v1/settings/sso/providers/" + made.ID.String(), body: map[string]any{"bogus": 1}}); w.Code != http.StatusUnprocessableEntity {
			t.Errorf("update with an unknown field: %d", w.Code)
		}
		if w := r.do(call{method: "DELETE", path: "/api/v1/settings/sso/providers/" + made.ID.String()}); w.Code != http.StatusNoContent {
			t.Errorf("delete: %d %s", w.Code, w.Body)
		}
	})

	t.Run("signed out", func(t *testing.T) {
		r.identity = nil
		for _, c := range []call{
			{method: "GET", path: "/api/v1/auth/identities"},
			{method: "GET", path: "/api/v1/settings/sso"},
			{method: "POST", path: "/api/v1/auth/step-up/oidc/begin", body: map[string]string{}},
			{method: "GET", path: "/api/v1/settings/sso/saml"},
		} {
			if w := r.do(c); w.Code != http.StatusUnauthorized {
				t.Errorf("%s %s: %d", c.method, c.path, w.Code)
			}
		}
	})
}

func do1(r *apiRig, method, path string) *httptest.ResponseRecorder {
	return r.do(call{method: method, path: path})
}

// A SAML identity provider that signs what the tests make it say.
type samlIDP struct {
	t    *testing.T
	p    *saml.IdentityProvider
	cert *x509.Certificate
	sp   *saml.EntityDescriptor
	who  string
}

type oneSession struct{ i *samlIDP }

func (o oneSession) GetSession(http.ResponseWriter, *http.Request, *saml.IdpAuthnRequest) *saml.Session {
	return &saml.Session{ID: uuid.NewString(), CreateTime: time.Now(), ExpireTime: time.Now().Add(time.Hour), Index: "1", NameID: o.i.who, UserEmail: o.i.who}
}

type theSP struct{ i *samlIDP }

func (o theSP) GetServiceProvider(*http.Request, string) (*saml.EntityDescriptor, error) {
	return o.i.sp, nil
}

var formField = regexp.MustCompile(`name="(SAMLResponse|RelayState)" value="([^"]*)"`)

func newSAMLIDP(t *testing.T, spMetadata []byte) *samlIDP {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tpl := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "idp.test"}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour)}
	der, err := x509.CreateCertificate(rand.Reader, tpl, tpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, _ := x509.ParseCertificate(der)
	i := &samlIDP{t: t, cert: cert}
	if i.sp, err = samlsp.ParseMetadata(spMetadata); err != nil {
		t.Fatal(err)
	}
	sso, _ := url.Parse("https://idp.test/sso")
	meta, _ := url.Parse("https://idp.test/entity")
	i.p = &saml.IdentityProvider{Key: key, Signer: key, Certificate: cert, MetadataURL: *meta, SSOURL: *sso, ServiceProviderProvider: theSP{i}, SessionProvider: oneSession{i}}
	return i
}

func (i *samlIDP) answer(authnURL, who string) url.Values {
	i.t.Helper()
	i.who = who
	w := httptest.NewRecorder()
	i.p.ServeSSO(w, httptest.NewRequest(http.MethodGet, authnURL, nil))
	form := url.Values{}
	for _, m := range formField.FindAllStringSubmatch(w.Body.String(), -1) {
		form.Set(m[1], html.UnescapeString(m[2]))
	}
	if form.Get("SAMLResponse") == "" {
		i.t.Fatalf("the identity provider answered %d: %s", w.Code, w.Body)
	}
	return form
}

func TestSAMLRoutes(t *testing.T) {
	r := newAPIRig(t)
	alex := r.user(ssotest.Alex)

	// The service provider's metadata: what an identity provider is given.
	w := r.do(call{method: "GET", path: sso.SAMLMetadataPath})
	if w.Code != http.StatusOK || !strings.HasPrefix(w.Header().Get("Content-Type"), "application/samlmetadata+xml") ||
		!strings.Contains(w.Body.String(), r.svc.SAMLACSURL()) || !strings.Contains(w.Header().Get("Content-Disposition"), "easyrmm-saml-metadata.xml") {
		t.Fatalf("metadata: %d %v %s", w.Code, w.Header(), w.Body)
	}
	i := newSAMLIDP(t, w.Body.Bytes())

	r.as(alex, rbac.RoleTechnician, nil)
	if w := r.do(call{method: "GET", path: "/api/v1/settings/sso/saml"}); w.Code != http.StatusForbidden {
		t.Errorf("settings as a technician: %d", w.Code)
	}
	r.as(alex, rbac.RoleSuperAdmin, nil)
	in := map[string]any{"name": "Okta", "entityId": "https://idp.test/entity", "ssoUrl": "https://idp.test/sso", "allowedDomains": []string{"sso.test"}, "enabled": true,
		"certificate": string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: i.cert.Raw}))}
	w = r.do(call{method: "POST", path: "/api/v1/settings/sso/saml/providers", body: in})
	var p sso.SAMLProvider
	if err := json.Unmarshal(w.Body.Bytes(), &p); err != nil || w.Code != http.StatusCreated {
		t.Fatalf("create: %d %s", w.Code, w.Body)
	}
	if w := r.do(call{method: "POST", path: "/api/v1/settings/sso/saml/providers", body: map[string]any{"bogus": 1}}); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("create with an unknown field: %d", w.Code)
	}
	w = r.do(call{method: "GET", path: "/api/v1/settings/sso/saml"})
	if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), r.svc.SAMLACSURL()) || !strings.Contains(w.Body.String(), p.ID.String()) {
		t.Fatalf("list: %d %s", w.Code, w.Body)
	}
	in["name"] = "Okta renamed"
	if w := r.do(call{method: "PUT", path: "/api/v1/settings/sso/saml/providers/" + p.ID.String(), body: in}); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), "renamed") {
		t.Errorf("update: %d %s", w.Code, w.Body)
	}
	if w := r.do(call{method: "PUT", path: "/api/v1/settings/sso/saml/providers/" + p.ID.String(), body: map[string]any{"bogus": 1}}); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("update with an unknown field: %d", w.Code)
	}
	if w := r.do(call{method: "POST", path: "/api/v1/settings/sso/saml/metadata", body: map[string]string{"url": "http://idp.test/metadata"}}); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("metadata from a URL that is not https: %d %s", w.Code, w.Body)
	}
	if w := r.do(call{method: "POST", path: "/api/v1/settings/sso/saml/metadata", body: map[string]any{"bogus": 1}}); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("metadata with an unknown field: %d", w.Code)
	}
	if w := r.do(call{method: "POST", path: "/api/v1/settings/sso/saml/providers/" + p.ID.String() + "/test"}); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), "Signing certificate") {
		t.Errorf("test: %d %s", w.Code, w.Body)
	}
	for _, id := range []string{"bad", uuid.NewString()} {
		for _, c := range []call{
			{method: "PUT", path: "/api/v1/settings/sso/saml/providers/" + id, body: in},
			{method: "DELETE", path: "/api/v1/settings/sso/saml/providers/" + id},
			{method: "POST", path: "/api/v1/settings/sso/saml/providers/" + id + "/test"},
		} {
			if w := r.do(c); w.Code != http.StatusNotFound {
				t.Errorf("%s %s: %d", c.method, c.path, w.Code)
			}
		}
	}

	// A sign-in: the redirect with its cookie, the identity provider's POST to the assertion consumer service.
	r.identity = nil
	start := r.do(call{method: "GET", path: "/api/v1/auth/saml/" + p.ID.String() + "/start?returnTo=/devices"})
	c := cookieOf(start, "easyrmm_saml")
	if start.Code != http.StatusSeeOther || !strings.HasPrefix(location(start), "https://idp.test/sso?") || c == nil || !c.HttpOnly {
		t.Fatalf("start: %d %s %+v", start.Code, location(start), c)
	}
	moved := r.do(call{method: "GET", path: "/api/v1/auth/saml/" + p.ID.String() + "/start?returnTo=/devices", host: "elsewhere.test"})
	if !strings.HasPrefix(location(moved), r.public.String()+"/api/v1/auth/saml/"+p.ID.String()+"/start?returnTo=") {
		t.Errorf("another host: %s", location(moved))
	}
	moved = r.do(call{method: "GET", path: "/api/v1/auth/saml/" + p.ID.String() + "/start", host: "elsewhere.test"})
	if location(moved) != r.public.String()+"/api/v1/auth/saml/"+p.ID.String()+"/start" {
		t.Errorf("another host, no return path: %s", location(moved))
	}
	for _, id := range []string{"bad", uuid.NewString()} {
		if w := r.do(call{method: "GET", path: "/api/v1/auth/saml/" + id + "/start"}); location(w) != "/login?sso_error=unavailable" {
			t.Errorf("start %s: %s", id, location(w))
		}
	}
	form := i.answer(location(start), ssotest.Alex)
	acs := r.do(call{method: "POST", path: sso.SAMLACSPath, form: form, cookies: []*http.Cookie{c}})
	if acs.Code != http.StatusSeeOther || location(acs) != "/login?returnTo=%2Fdevices" || cookieOf(acs, "easyrmm_session") == nil {
		t.Fatalf("acs: %d %s %v", acs.Code, location(acs), acs.Header())
	}
	if ck := cookieOf(acs, "easyrmm_saml"); ck == nil || ck.MaxAge >= 0 {
		t.Errorf("the flow cookie is not cleared: %+v", ck)
	}
	// With no flow, or a refused response, the sign-in page says why.
	if w := r.do(call{method: "POST", path: sso.SAMLACSPath, form: form}); location(w) != "/login?sso_error=expired" {
		t.Errorf("acs without the flow: %s", location(w))
	}
	// A body that cannot be read as a form.
	req := httptest.NewRequest(http.MethodPost, sso.SAMLACSPath, strings.NewReader("%zz"))
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	bad := httptest.NewRecorder()
	r.mux.ServeHTTP(bad, req)
	if location(bad) != "/login?sso_error=provider" {
		t.Errorf("acs with a body that is no form: %s", location(bad))
	}
	// Logout at the provider does nothing here but show the sign-in page.
	for _, m := range []string{"GET", "POST"} {
		if w := r.do(call{method: m, path: sso.SAMLSLOPath}); w.Code != http.StatusSeeOther || location(w) != "/login" {
			t.Errorf("slo %s: %d %s", m, w.Code, location(w))
		}
	}

	if w := r.do(call{method: "DELETE", path: "/api/v1/settings/sso/saml/providers/" + p.ID.String()}); w.Code != http.StatusUnauthorized {
		t.Errorf("signed out: %d", w.Code)
	}
	r.as(alex, rbac.RoleSuperAdmin, nil)
	if w := r.do(call{method: "DELETE", path: "/api/v1/settings/sso/saml/providers/" + p.ID.String()}); w.Code != http.StatusNoContent {
		t.Errorf("delete: %d %s", w.Code, w.Body)
	}
}
