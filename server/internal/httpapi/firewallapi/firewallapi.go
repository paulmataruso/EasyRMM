// Package firewallapi serves the Windows Firewall module's policy templates
// and drift checks to the console (ADR-0089). The module's device actions use
// the generic winmod routes.
package firewallapi

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/firewall"
)

// API serves the firewall routes.
type API struct {
	svc *firewall.Service
}

// New builds the API.
func New(svc *firewall.Service) *API { return &API{svc: svc} }

// Register mounts the routes. Every route requires a fully signed-in session;
// the service checks device.view to read and device.configure to change.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/firewall/presets", a.presets)
	r("GET /api/v1/firewall/templates", a.listTemplates)
	r("POST /api/v1/firewall/templates", a.createTemplate)
	r("PUT /api/v1/firewall/templates/{id}", a.updateTemplate)
	r("DELETE /api/v1/firewall/templates/{id}", a.deleteTemplate)
	r("GET /api/v1/devices/{id}/firewall/drift", a.getDrift)
	r("POST /api/v1/devices/{id}/firewall/drift", a.checkDrift)
}

func (a *API) presets(w http.ResponseWriter, _ *http.Request) error {
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[firewall.Preset]{Items: firewall.Presets()})
	return nil
}

func (a *API) listTemplates(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.QueryID(r, "organizationId")
	if err != nil {
		return err
	}
	items, err := a.svc.ListTemplates(r.Context(), httpapi.Caller(r), org)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[*firewall.Template]{Items: items})
	return nil
}

func (a *API) createTemplate(w http.ResponseWriter, r *http.Request) error {
	var in firewall.TemplateInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.CreateTemplate(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, out)
	return nil
}

func (a *API) updateTemplate(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in firewall.TemplateInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.UpdateTemplate(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) deleteTemplate(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteTemplate(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusNoContent, nil)
	return nil
}

func (a *API) getDrift(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.GetDrift(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) checkDrift(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		TemplateID uuid.UUID `json:"templateId"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.CheckDrift(r.Context(), httpapi.Caller(r), id, in.TemplateID)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}
