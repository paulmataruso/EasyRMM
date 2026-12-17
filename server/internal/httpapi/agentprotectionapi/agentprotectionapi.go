// Package agentprotectionapi serves an organization's Windows agent tamper
// protection: the switch, and the uninstall password (ADR-0116). Everything
// needs org.manage in the organization; setting and showing the password also
// need step-up.
package agentprotectionapi

import (
	"net/http"

	"github.com/paulmataruso/easyrmm/server/internal/agentprotection"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// API serves the routes.
type API struct {
	svc      *agentprotection.Service
	sessions *httpapi.Sessions
}

// New builds the API; sessions asks for the step-up.
func New(svc *agentprotection.Service, sessions *httpapi.Sessions) *API {
	return &API{svc: svc, sessions: sessions}
}

const base = "/api/v1/organizations/{id}/agent-protection"

// Register mounts the routes.
func (a *API) Register(mux *http.ServeMux) {
	plain := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	stepped := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(a.sessions.RequireStepUp(httpapi.Handle(h))))
	}
	plain("GET "+base, a.get)
	plain("PUT "+base, a.setEnabled)
	stepped("PUT "+base+"/password", a.setPassword)
	stepped("POST "+base+"/password/reveal", a.reveal)
}

func (a *API) get(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.Get(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) setEnabled(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Enabled bool `json:"enabled"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.SetEnabled(r.Context(), httpapi.Caller(r), id, in.Enabled)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) setPassword(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Password string `json:"password"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.SetPassword(r.Context(), httpapi.Caller(r), id, in.Password)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) reveal(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	pw, err := a.svc.RevealPassword(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]string{"password": pw})
	return nil
}
