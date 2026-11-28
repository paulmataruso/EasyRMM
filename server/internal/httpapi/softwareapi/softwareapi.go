// Package softwareapi serves the software catalog and its policies to the
// console (ADR-0028).
package softwareapi

import (
	"net/http"

	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/software"
)

// API serves the software catalog routes.
type API struct {
	svc *software.Service
}

// New builds the API.
func New(svc *software.Service) *API { return &API{svc: svc} }

// Register mounts the routes. Every route requires a fully signed-in session;
// the service checks software.manage (software.view for a device's policies).
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/software/catalog", a.listEntries)
	r("POST /api/v1/software/catalog", a.createEntry)
	r("GET /api/v1/software/catalog/{id}", a.getEntry)
	r("PUT /api/v1/software/catalog/{id}", a.updateEntry)
	r("DELETE /api/v1/software/catalog/{id}", a.deleteEntry)
	r("GET /api/v1/software/policies", a.listPolicies)
	r("POST /api/v1/software/policies", a.createPolicy)
	r("PUT /api/v1/software/policies/{id}", a.updatePolicy)
	r("DELETE /api/v1/software/policies/{id}", a.deletePolicy)
	r("POST /api/v1/software/policies/{id}/apply", a.applyPolicy)
	r("GET /api/v1/software/devices/{id}/policies", a.devicePolicies)
}

func (a *API) listEntries(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.QueryID(r, "organizationId")
	if err != nil {
		return err
	}
	items, err := a.svc.ListEntries(r.Context(), httpapi.Caller(r), org)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[*software.Entry]{Items: items})
	return nil
}

func (a *API) createEntry(w http.ResponseWriter, r *http.Request) error {
	var in software.EntryInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.CreateEntry(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, out)
	return nil
}

func (a *API) getEntry(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.GetEntry(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) updateEntry(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in software.EntryInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.UpdateEntry(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) deleteEntry(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteEntry(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusNoContent, nil)
	return nil
}

func (a *API) listPolicies(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.QueryID(r, "organizationId")
	if err != nil {
		return err
	}
	items, err := a.svc.ListPolicies(r.Context(), httpapi.Caller(r), org)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[*software.Policy]{Items: items})
	return nil
}

func (a *API) createPolicy(w http.ResponseWriter, r *http.Request) error {
	var in software.PolicyInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.CreatePolicy(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, out)
	return nil
}

func (a *API) updatePolicy(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in software.PolicyInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.UpdatePolicy(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) deletePolicy(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeletePolicy(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusNoContent, nil)
	return nil
}

func (a *API) applyPolicy(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.ApplyPolicy(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) devicePolicies(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.DevicePolicies(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[software.DevicePolicy]{Items: items})
	return nil
}
