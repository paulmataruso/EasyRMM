// Package warrantyapi serves the warranty settings and each asset's warranty
// lookup (ADR-0118).
package warrantyapi

import (
	"net/http"

	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/warranty"
)

// API serves the warranty routes.
type API struct{ svc *warranty.Service }

// New builds the API.
func New(svc *warranty.Service) *API { return &API{svc: svc} }

// Register mounts the routes. Every route requires a fully signed-in session.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/settings/warranty", a.settings)
	r("PUT /api/v1/settings/warranty/{vendor}", a.set)
	r("DELETE /api/v1/settings/warranty/{vendor}", a.remove)
	r("GET /api/v1/assets/{id}/warranty", a.get)
	r("POST /api/v1/assets/{id}/warranty/refresh", a.refresh)
}

func (a *API) settings(w http.ResponseWriter, r *http.Request) error {
	s, err := a.svc.GetSettings(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, s)
	return nil
}

func (a *API) set(w http.ResponseWriter, r *http.Request) error {
	var in warranty.VendorInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.svc.SetVendor(r.Context(), httpapi.Caller(r), r.PathValue("vendor"), in); err != nil {
		return err
	}
	return a.settings(w, r)
}

func (a *API) remove(w http.ResponseWriter, r *http.Request) error {
	if err := a.svc.RemoveVendor(r.Context(), httpapi.Caller(r), r.PathValue("vendor")); err != nil {
		return err
	}
	return a.settings(w, r)
}

func (a *API) get(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	d, err := a.svc.Get(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, d)
	return nil
}

func (a *API) refresh(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	d, err := a.svc.Refresh(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, d)
	return nil
}
