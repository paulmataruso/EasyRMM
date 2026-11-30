// Package automationapi exposes automation workflows and their executions
// to the console (ADR-0093).
package automationapi

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/automation"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// API serves the automation routes.
type API struct {
	svc    *automation.Service
	engine *automation.Engine
}

// New builds the API.
func New(svc *automation.Service, engine *automation.Engine) *API {
	return &API{svc: svc, engine: engine}
}

// Register mounts the routes. Every route requires a fully signed-in session.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/automations", a.list)
	r("POST /api/v1/automations", a.create)
	r("GET /api/v1/automations/{id}", a.get)
	r("PUT /api/v1/automations/{id}", a.update)
	r("DELETE /api/v1/automations/{id}", a.delete)
	r("POST /api/v1/automations/{id}/execute", a.execute)
	r("GET /api/v1/automations/{id}/executions", a.listRuns)
	r("GET /api/v1/automation-executions/{id}", a.getRun)
}

func (a *API) list(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.QueryID(r, "organizationId")
	if err != nil {
		return err
	}
	items, err := a.svc.List(r.Context(), httpapi.Caller(r), org)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[*automation.Workflow]{Items: items})
	return nil
}

func (a *API) create(w http.ResponseWriter, r *http.Request) error {
	var in automation.Input
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	wf, err := a.svc.Create(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, wf)
	return nil
}

func (a *API) get(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	wf, err := a.svc.Get(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, wf)
	return nil
}

func (a *API) update(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var p automation.Patch
	if err := httpapi.DecodeJSON(w, r, &p); err != nil {
		return err
	}
	wf, err := a.svc.Update(r.Context(), httpapi.Caller(r), id, p)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, wf)
	return nil
}

func (a *API) delete(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.Delete(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// executeInput optionally names the device a manual run is about.
type executeInput struct {
	DeviceID uuid.UUID `json:"deviceId"`
}

func (a *API) execute(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in executeInput
	if r.ContentLength != 0 {
		if err := httpapi.DecodeJSON(w, r, &in); err != nil {
			return err
		}
	}
	exec, err := a.engine.RunManual(r.Context(), httpapi.Caller(r), id, in.DeviceID)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, map[string]string{"executionId": exec.String()})
	return nil
}

func (a *API) listRuns(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	limit, err := httpapi.QueryCount(r, "limit", 50, 1, 200)
	if err != nil {
		return err
	}
	items, err := a.svc.ListRuns(r.Context(), httpapi.Caller(r), id, limit)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[*automation.Run]{Items: items})
	return nil
}

func (a *API) getRun(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	run, err := a.svc.GetRun(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, run)
	return nil
}
