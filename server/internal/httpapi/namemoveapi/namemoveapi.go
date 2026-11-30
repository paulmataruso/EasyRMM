// Package namemoveapi exposes moving agents to a new name (ADR-0061, slice 4):
// the moves so far, starting one and moving back. Every route needs
// settings.manage; starting and moving back also need step-up authentication.
// No response carries a key.
package namemoveapi

import (
	"errors"
	"net/http"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/namemoves"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// API serves the routes.
type API struct {
	svc *namemoves.Service
	// env is the pair .env names: the primary pair while there has been no
	// move.
	env      namemoves.Pair
	sessions *httpapi.Sessions
	// addresses are the console addresses this server is configured to answer on.
	addresses []string
}

// New builds the API; sessions asks for the step-up.
func New(svc *namemoves.Service, env namemoves.Pair, sessions *httpapi.Sessions) *API {
	return &API{svc: svc, env: env, sessions: sessions}
}

// WithAddresses gives the console addresses the server is configured on, which
// the page offers as places to move to.
func (a *API) WithAddresses(addresses []string) *API {
	a.addresses = addresses
	return a
}

const base = "/api/v1/settings/names"

// Register mounts the routes.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, stepUp bool, h httpapi.HandlerFunc) {
		var handler http.Handler = httpapi.Handle(h) //nolint:staticcheck // the step-up wrapper returns the interface
		if stepUp {
			handler = a.sessions.RequireStepUp(handler)
		}
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(func(w http.ResponseWriter, r *http.Request) error {
			if !httpapi.Can(r, rbac.PermSettingsManage, rbac.Resource{}) {
				return apperr.Forbidden()
			}
			handler.ServeHTTP(w, r)
			return nil
		})))
	}
	r("GET "+base, false, a.status)
	r("POST "+base+"/move", true, a.move)
	r("POST "+base+"/move-back", true, a.back)
}

type moveBody struct {
	Console string `json:"console"`
	Mesh    string `json:"mesh"`
}

func (a *API) status(w http.ResponseWriter, r *http.Request) error {
	moves, primary, err := a.svc.Status(r.Context(), a.env)
	if err != nil {
		return err
	}
	if moves == nil {
		moves = []namemoves.Move{}
	}
	moved, total, err := a.svc.Progress(r.Context(), primary.Console)
	if err != nil {
		return err
	}
	addresses := a.addresses
	if addresses == nil {
		addresses = []string{}
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{
		"primary": primary, "moves": moves, "generation": namemoves.Generation(moves),
		"addresses": addresses, "devices": map[string]int{"moved": moved, "total": total},
	})
	return nil
}

func (a *API) move(w http.ResponseWriter, r *http.Request) error {
	var in moveBody
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	m, err := a.svc.Start(r.Context(), httpapi.Actor(r), a.env, namemoves.Pair{Console: in.Console, Mesh: in.Mesh}, "console")
	if err != nil {
		return mapErr(err)
	}
	httpapi.WriteJSON(w, http.StatusAccepted, m)
	return nil
}

func (a *API) back(w http.ResponseWriter, r *http.Request) error {
	m, err := a.svc.Back(r.Context(), httpapi.Actor(r))
	if err != nil {
		return mapErr(err)
	}
	httpapi.WriteJSON(w, http.StatusAccepted, m)
	return nil
}

func conflict(code, msg string) error {
	return &httpapi.Error{Status: http.StatusConflict, Code: code, Message: msg}
}

func mapErr(err error) error {
	switch {
	case errors.Is(err, namemoves.ErrInvalid):
		return httpapi.BadRequest("Give the new name as an https address, such as https://rmm.example.com.")
	case errors.Is(err, namemoves.ErrSame):
		return conflict("same", "Agents already use that name.")
	case errors.Is(err, namemoves.ErrNotServed):
		return conflict("not_served", "This server does not serve agents on that address yet. Add the name first (Settings, certificates).")
	case errors.Is(err, namemoves.ErrHeld):
		return conflict("held", "The server is being upgraded or rolled back. Try again when it has finished.")
	case errors.Is(err, namemoves.ErrNothing):
		return conflict("nothing", strings.TrimPrefix(err.Error(), "namemoves: "))
	}
	return err
}
