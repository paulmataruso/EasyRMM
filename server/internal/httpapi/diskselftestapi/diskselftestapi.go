// Package diskselftestapi exposes drive self-tests to the console
// (ADR-0065, slice 7).
package diskselftestapi

import (
	"net/http"

	"github.com/paulmataruso/easyrmm/server/internal/diskselftest"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// API serves the self-test route.
type API struct {
	svc *diskselftest.Service
}

// New builds the API.
func New(svc *diskselftest.Service) *API { return &API{svc: svc} }

// Register mounts the route. It requires a fully signed-in session, and
// answers 202 with the job it started.
func (a *API) Register(mux *http.ServeMux) {
	mux.Handle("POST /api/v1/devices/{id}/disks/{key}/self-test", httpapi.RequireActive(httpapi.Handle(a.start)))
	mux.Handle("POST /api/v1/devices/{id}/windows-diagnostics", httpapi.RequireActive(httpapi.Handle(a.diagnose)))
}

type diagnoseInput struct {
	Action string `json:"action"`
	Volume string `json:"volume"`
}

// diagnose runs the volume scan or the memory test on a Windows computer.
func (a *API) diagnose(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in diagnoseInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	j, err := a.svc.Diagnose(r.Context(), httpapi.Caller(r), id, in.Action, in.Volume)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, j)
	return nil
}

type startInput struct {
	Action string `json:"action"`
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
	j, err := a.svc.Start(r.Context(), httpapi.Caller(r), id, r.PathValue("key"), in.Action)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, j)
	return nil
}
