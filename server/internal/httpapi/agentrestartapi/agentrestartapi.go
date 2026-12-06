// Package agentrestartapi exposes the restart of a device's agent to the
// console.
package agentrestartapi

import (
	"net/http"

	"github.com/paulmataruso/easyrmm/server/internal/agentrestart"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// API serves the restart route.
type API struct{ svc *agentrestart.Service }

// New builds the API.
func New(svc *agentrestart.Service) *API { return &API{svc: svc} }

// Register mounts the route. It requires a fully signed-in session, and
// answers 202 with the job it started.
func (a *API) Register(mux *http.ServeMux) {
	mux.Handle("POST /api/v1/devices/{id}/agent-restart", httpapi.RequireActive(httpapi.Handle(a.start)))
}

type startInput struct {
	Confirm string `json:"confirm"`
}

func (a *API) start(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in startInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	j, err := a.svc.Start(r.Context(), httpapi.Caller(r), id, in.Confirm)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, j)
	return nil
}
