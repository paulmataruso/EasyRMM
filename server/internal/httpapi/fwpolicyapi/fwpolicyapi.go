// Package fwpolicyapi exposes the inbound firewall wizard's server side to
// the console (ADR-0101): read a computer's policy, preview a specification,
// apply it (second factor, typed name) and undo it. Keeping and reverting go
// through the changes routes.
package fwpolicyapi

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/fwpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// API serves the routes.
type API struct {
	svc      *fwpolicy.Service
	sessions *httpapi.Sessions
}

// New builds the API.
func New(svc *fwpolicy.Service, sessions *httpapi.Sessions) *API {
	return &API{svc: svc, sessions: sessions}
}

// Register mounts the routes. Apply and undo ask for a second factor.
func (a *API) Register(mux *http.ServeMux) {
	const dev = "/api/v1/devices/{id}/firewall/policy"
	mux.Handle("GET "+dev, httpapi.RequireActive(httpapi.Handle(a.get)))
	mux.Handle("GET "+dev+"/ports", httpapi.RequireActive(httpapi.Handle(a.ports)))
	mux.Handle("POST "+dev+"/preview", httpapi.RequireActive(httpapi.Handle(a.preview)))
	mux.Handle("POST "+dev+"/apply", httpapi.RequireActive(a.sessions.RequireStepUp(httpapi.Handle(a.apply))))
	mux.Handle("POST "+dev+"/undo", httpapi.RequireActive(a.sessions.RequireStepUp(httpapi.Handle(a.undo))))
	mux.Handle("GET /api/v1/me/address", httpapi.RequireActive(httpapi.Handle(a.address)))
}

func (a *API) get(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	st, err := a.svc.Get(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, st)
	return nil
}

// ports answers with the SSH and Remote Desktop ports the computer reported.
func (a *API) ports(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	p, err := a.svc.Ports(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, p)
	return nil
}

func (a *API) preview(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var spec fwpolicy.Spec
	if err := httpapi.DecodeJSON(w, r, &spec); err != nil {
		return err
	}
	p, err := a.svc.Preview(r.Context(), httpapi.Caller(r), id, spec)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, p)
	return nil
}

type applyInput struct {
	OpID    uuid.UUID `json:"opId"`
	SpecSha string    `json:"specSha"`
	Confirm string    `json:"confirm"`
}

func (a *API) apply(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in applyInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	j, err := a.svc.Apply(r.Context(), httpapi.Caller(r), id, in.OpID, in.SpecSha, in.Confirm)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, j)
	return nil
}

type undoInput struct {
	Confirm string `json:"confirm"`
}

func (a *API) undo(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in undoInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	j, err := a.svc.Undo(r.Context(), httpapi.Caller(r), id, in.Confirm)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, j)
	return nil
}

// address answers with the address EasyRMM sees the signed-in person's
// requests come from. Behind NAT or a VPN it may differ from what the
// computer sees, and the console says so.
func (a *API) address(w http.ResponseWriter, r *http.Request) error {
	httpapi.WriteJSON(w, http.StatusOK, map[string]string{"address": httpapi.ClientIP(r).String()})
	return nil
}
