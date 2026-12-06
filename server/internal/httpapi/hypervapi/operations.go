// Package hypervapi serves the Hyper-V module's own routes, beside the generic winmod action route (ADR-0099): the
// records of operations, the close of a record whose host is away, and the confirmation of a held run. Resume, Roll back,
// Close, Release hold and Cancel are winmod actions and go through POST /api/v1/devices/{id}/winmod/{action}.
package hypervapi

import (
	"net/http"

	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
)

// StepUp is what the API asks of the session (httpapi.Sessions).
type StepUp interface {
	StepUp(r *http.Request) error
}

// API serves the routes.
type API struct {
	ops    *hyperv.Service
	jobs   *jobs.Service
	stepUp StepUp
}

// New builds the API.
func New(ops *hyperv.Service, j *jobs.Service, stepUp StepUp) *API {
	return &API{ops: ops, jobs: j, stepUp: stepUp}
}

// Register mounts the routes. Every route requires a fully signed-in session; the services check permissions.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/devices/{id}/hyperv/operations", a.list)
	r("GET /api/v1/hyperv/operations/{id}", a.get)
	r("POST /api/v1/hyperv/operations/{id}/close-offline", a.closeOffline)
	r("POST /api/v1/hyperv/held-runs/{id}/run-now", a.runNow)
}

// list answers the operations of a computer: open ones first, then the latest ended ones.
func (a *API) list(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.ops.ListForDevice(r.Context(), httpapi.Caller(r), id, 50)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"items": items})
	return nil
}

// get answers one operation, for the console that has just been told 409 operation_exists, and for polling.
func (a *API) get(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	rec, err := a.ops.Get(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, rec)
	return nil
}

// closeOffline closes an operation whose host does not answer. It needs the typed confirmation and a step-up, as the close
// of an operation does.
func (a *API) closeOffline(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Confirm string `json:"confirm"`
		Epoch   int    `json:"epoch"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	rec, err := a.ops.CloseOffline(r.Context(), httpapi.Caller(r), id, in.Confirm, in.Epoch, func() error { return a.stepUp.StepUp(r) })
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, rec)
	return nil
}

// runNow lets a held one-off run go: the restart, shutdown or installer that a Hyper-V hold kept back and that never
// goes by itself.
func (a *API) runNow(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.jobs.RunNow(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}
