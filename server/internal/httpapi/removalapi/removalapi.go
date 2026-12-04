// Package removalapi exposes removing a device (ADR-0050): asking its
// agent to uninstall itself, withdrawing that, and removing it by force.
package removalapi

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// StepUp is what the API asks of the session (httpapi.Sessions).
type StepUp interface {
	StepUp(r *http.Request) error
}

// API serves the removal routes.
type API struct {
	agents  *agents.Service
	devices *devices.Service
	stepUp  StepUp
}

// New builds the API.
func New(a *agents.Service, d *devices.Service, stepUp StepUp) *API {
	return &API{agents: a, devices: d, stepUp: stepUp}
}

// Register mounts the routes. Every route requires a fully signed-in
// session; the service checks permissions.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("POST /api/v1/devices/{id}/removal", a.request)
	r("DELETE /api/v1/devices/{id}/removal", a.cancel)
	r("DELETE /api/v1/devices/{id}", a.force)
	r("POST /api/v1/devices/bulk-removal", a.bulk)
	r("GET /api/v1/removed-devices/left-behind", a.leftBehind)
	r("POST /api/v1/removed-devices/left-behind/settle", a.settleLeftBehind)
}

// settleLeftBehind records that the listed removed devices are settled:
// their remote access was removed, or the warning is dismissed (ADR-0071).
func (a *API) settleLeftBehind(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		DeviceIDs []uuid.UUID `json:"deviceIds"`
		How       string      `json:"how"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.agents.SettleLeftBehind(r.Context(), httpapi.Caller(r), in.DeviceIDs, in.How); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// leftBehind lists removed Windows devices whose MeshAgent may remain
// (ADR-0071).
func (a *API) leftBehind(w http.ResponseWriter, r *http.Request) error {
	items, err := a.agents.ListLeftBehind(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"items": items})
	return nil
}

// Result answers a removal request: the device while it waits for its
// agent, none once it is removed.
type Result struct {
	// Status is agents.RemovalAsked or agents.RemovalDone.
	Status string          `json:"status"`
	Device *devices.Device `json:"device,omitempty"`
}

func (a *API) request(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	c := httpapi.Caller(r)
	status, err := a.agents.RequestRemoval(r.Context(), c, id)
	if err != nil {
		return err
	}
	out := Result{Status: status}
	if status == agents.RemovalAsked {
		if out.Device, err = a.devices.Get(r.Context(), c, id); err != nil {
			return err
		}
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) cancel(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	c := httpapi.Caller(r)
	if err := a.agents.CancelRemoval(r.Context(), c, id); err != nil {
		return err
	}
	d, err := a.devices.Get(r.Context(), c, id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, d)
	return nil
}

func (a *API) force(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.agents.ForceRemove(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// bulk removes the chosen devices as the single routes do (ADR-0050): each is
// asked to uninstall itself, or with force removed at once. It needs a second
// factor within five minutes; each device is checked on its own, and one that
// may not be removed is listed with the reason.
func (a *API) bulk(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		DeviceIDs []uuid.UUID `json:"deviceIds"`
		Force     bool        `json:"force"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.stepUp.StepUp(r); err != nil {
		return err
	}
	out, err := a.agents.BulkRemoval(r.Context(), httpapi.Caller(r), in.DeviceIDs, in.Force)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}
