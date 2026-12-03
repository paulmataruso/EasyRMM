// Package hardwareapi exposes devices' disk health to the console
// (ADR-0065).
package hardwareapi

import (
	"net/http"
	"strconv"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/hardware"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// API serves the hardware routes.
type API struct {
	svc *hardware.Service
}

// New builds the API.
func New(svc *hardware.Service) *API { return &API{svc: svc} }

// Register mounts the routes. Every route requires a fully signed-in
// session; whoever may view a device may view its disks.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/devices/{id}/disks", a.disks)
	r("GET /api/v1/devices/{id}/disks/{key}", a.disk)
	r("GET /api/v1/devices/{id}/hardware-health", a.items)
	r("GET /api/v1/devices/{id}/hardware-health/history", a.history)
	r("POST /api/v1/devices/{id}/hardware-health/read", a.read)
}

// history gives one thing's samples: ?kind=&key=&days= (30 by default).
func (a *API) history(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	days := 30
	if v := r.URL.Query().Get("days"); v != "" {
		if days, err = strconv.Atoi(v); err != nil {
			return apperr.Invalid("days", "Use a number of days from 1 to 730.")
		}
	}
	out, err := a.svc.History(r.Context(), httpapi.Caller(r), id, r.URL.Query().Get("kind"), r.URL.Query().Get("key"), days)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

// read asks the device's agent for a hardware reading at once.
func (a *API) read(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.ReadNow(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// items lists a device's memory modules, batteries, hardware errors, sensors
// and RAID arrays with their states.
func (a *API) items(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.Items(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[hardware.ItemView]{Items: items})
	return nil
}

func (a *API) disks(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.Disks(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[*hardware.Disk]{Items: items})
	return nil
}

func (a *API) disk(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.Disk(r.Context(), httpapi.Caller(r), id, r.PathValue("key"))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}
