package keystoreapi

import (
	"net/http"

	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// registerADAccount mounts the routes of the Active Directory account
// (ADR-0125). No route returns its password; revealing it is the
// credential's own reveal.
func (a *API) registerADAccount(r func(string, httpapi.HandlerFunc)) {
	r("GET /api/v1/ad-account", a.getADAccount)
	r("PUT /api/v1/ad-account", a.setADAccount)
	r("DELETE /api/v1/ad-account", a.removeADAccount)
	r("GET /api/v1/devices/{id}/ad-account", a.deviceADAccount)
}

func (a *API) getADAccount(w http.ResponseWriter, r *http.Request) error {
	kind, id, err := credentialSubject(r)
	if err != nil {
		return err
	}
	x, err := a.svc.ADAccountCardOf(r.Context(), httpapi.Caller(r), kind, id)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *API) setADAccount(w http.ResponseWriter, r *http.Request) error {
	kind, id, err := credentialSubject(r)
	if err != nil {
		return err
	}
	var in keystore.ADAccountInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.SetADAccount(r.Context(), httpapi.Caller(r), kind, id, in)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *API) removeADAccount(w http.ResponseWriter, r *http.Request) error {
	kind, id, err := credentialSubject(r)
	if err != nil {
		return err
	}
	if err := a.svc.RemoveADAccount(r.Context(), httpapi.Caller(r), kind, id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) deviceADAccount(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	x, err := a.svc.ADAccountForDevice(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}
