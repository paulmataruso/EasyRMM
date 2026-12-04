// Package bmcapi exposes a site's management controllers and its BMC reader to
// the console (ADR-0098).
package bmcapi

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/bmc"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// API serves the BMC routes.
type API struct{ svc *bmc.Service }

// New builds the API.
func New(svc *bmc.Service) *API { return &API{svc: svc} }

// Register mounts the routes. Every route requires a fully signed-in session;
// a change also needs a recent step-up, which the service checks.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/sites/{id}/bmcs", a.site)
	r("POST /api/v1/sites/{id}/bmcs", a.create)
	r("PUT /api/v1/sites/{id}/bmc-reader", a.setReader)
	r("PATCH /api/v1/bmcs/{id}", a.update)
	r("DELETE /api/v1/bmcs/{id}", a.remove)
	r("POST /api/v1/bmcs/{id}/pin/reset", a.resetPin)
	r("POST /api/v1/bmcs/{id}/read", a.read)
	r("GET /api/v1/devices/{id}/bmc", a.forDevice)
}

func (a *API) site(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.Site(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) forDevice(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.ForDevice(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[bmc.BMC]{Items: out})
	return nil
}

func (a *API) create(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in bmc.Input
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.Create(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, out)
	return nil
}

type readerInput struct {
	DeviceID *uuid.UUID `json:"deviceId"`
}

func (a *API) setReader(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in readerInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.svc.SetReader(r.Context(), httpapi.Caller(r), id, in.DeviceID); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) update(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in bmc.Patch
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.Update(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) remove(w http.ResponseWriter, r *http.Request) error {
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

func (a *API) resetPin(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.ResetPin(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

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
