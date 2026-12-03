// Package tenancyapi exposes organizations, sites and device groups.
package tenancyapi

import (
	"net/http"

	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/tenancy"
)

// API serves the tenancy routes.
type API struct {
	svc *tenancy.Service
	// fields checks and writes the custom field values of a PATCH.
	fields *docs.Service
}

// New builds the API.
func New(svc *tenancy.Service, fields *docs.Service) *API { return &API{svc: svc, fields: fields} }

// Register mounts the routes. Every route requires a fully signed-in session.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/organizations", a.listOrgs)
	r("POST /api/v1/organizations", a.createOrg)
	r("GET /api/v1/organizations/{id}", a.getOrg)
	r("PUT /api/v1/organizations/{id}", a.updateOrg)
	r("PATCH /api/v1/organizations/{id}", a.patchOrg)
	r("DELETE /api/v1/organizations/{id}", a.deleteOrg)
	r("PUT /api/v1/organizations/{id}/details", a.updateOrgDetails)
	r("GET /api/v1/organizations/{id}/sites", a.listOrgSites)
	r("POST /api/v1/organizations/{id}/sites", a.createSite)

	r("GET /api/v1/sites", a.listSites)
	r("GET /api/v1/sites/{id}", a.getSite)
	r("PUT /api/v1/sites/{id}", a.updateSite)
	r("PATCH /api/v1/sites/{id}", a.patchSite)
	r("DELETE /api/v1/sites/{id}", a.deleteSite)
	r("PUT /api/v1/sites/{id}/details", a.updateSiteDetails)
	r("GET /api/v1/sites/{id}/device-groups", a.listGroups)
	r("POST /api/v1/sites/{id}/device-groups", a.createGroup)

	r("GET /api/v1/device-groups/{id}", a.getGroup)
	r("PUT /api/v1/device-groups/{id}", a.updateGroup)
	r("DELETE /api/v1/device-groups/{id}", a.deleteGroup)
}

func (a *API) listOrgs(w http.ResponseWriter, r *http.Request) error {
	items, err := a.svc.ListOrganizations(r.Context(), httpapi.Caller(r), r.URL.Query().Get("q"))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[tenancy.Organization]{Items: items})
	return nil
}

func (a *API) getOrg(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	o, err := a.svc.GetOrganization(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, o)
	return nil
}

func (a *API) createOrg(w http.ResponseWriter, r *http.Request) error {
	var in tenancy.OrganizationInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	o, err := a.svc.CreateOrganization(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, o)
	return nil
}

func (a *API) updateOrg(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in tenancy.OrganizationInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	o, err := a.svc.UpdateOrganization(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, o)
	return nil
}

func (a *API) deleteOrg(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	confirmed, err := confirmedCounts(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteOrganization(r.Context(), httpapi.Caller(r), id, confirmed); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) updateOrgDetails(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in tenancy.OrganizationDetails
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	o, err := a.svc.UpdateOrganizationDetails(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, o)
	return nil
}

// confirmedCounts reads the documentation a deletion confirms, one query
// parameter per kind (?contacts=2&places=1); none confirms nothing.
func confirmedCounts(r *http.Request) (docs.Counts, error) {
	var out docs.Counts
	for _, kind := range docs.CountKinds {
		if !r.URL.Query().Has(kind) {
			continue
		}
		n, err := httpapi.QueryCount(r, kind, 0, 0, 1_000_000)
		if err != nil {
			return nil, err
		}
		if out == nil {
			out = docs.Counts{}
		}
		out[kind] = n
	}
	return out, nil
}

func (a *API) listOrgSites(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	c := httpapi.Caller(r)
	if _, err := a.svc.GetOrganization(r.Context(), c, id); err != nil {
		return err
	}
	items, err := a.svc.ListSites(r.Context(), c, id, r.URL.Query().Get("q"))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[tenancy.Site]{Items: items})
	return nil
}

func (a *API) listSites(w http.ResponseWriter, r *http.Request) error {
	orgID, err := httpapi.QueryID(r, "organizationId")
	if err != nil {
		return err
	}
	items, err := a.svc.ListSites(r.Context(), httpapi.Caller(r), orgID, r.URL.Query().Get("q"))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[tenancy.Site]{Items: items})
	return nil
}

func (a *API) createSite(w http.ResponseWriter, r *http.Request) error {
	orgID, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in tenancy.SiteInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	s, err := a.svc.CreateSite(r.Context(), httpapi.Caller(r), orgID, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, s)
	return nil
}

func (a *API) getSite(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	s, err := a.svc.GetSite(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, s)
	return nil
}

func (a *API) updateSite(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in tenancy.SiteInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	s, err := a.svc.UpdateSite(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, s)
	return nil
}

func (a *API) deleteSite(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	confirmed, err := confirmedCounts(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteSite(r.Context(), httpapi.Caller(r), id, confirmed); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) updateSiteDetails(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in tenancy.SiteDetails
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	s, err := a.svc.UpdateSiteDetails(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, s)
	return nil
}

func (a *API) listGroups(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.ListDeviceGroups(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[tenancy.DeviceGroup]{Items: items})
	return nil
}

func (a *API) getGroup(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	g, err := a.svc.GetDeviceGroup(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, g)
	return nil
}

func (a *API) createGroup(w http.ResponseWriter, r *http.Request) error {
	siteID, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in tenancy.DeviceGroupInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	g, err := a.svc.CreateDeviceGroup(r.Context(), httpapi.Caller(r), siteID, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, g)
	return nil
}

func (a *API) updateGroup(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in tenancy.DeviceGroupInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	g, err := a.svc.UpdateDeviceGroup(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, g)
	return nil
}

func (a *API) deleteGroup(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteDeviceGroup(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// customFieldsBody is the body of an organization's or a site's PATCH: the
// custom field values to set, by key, null to clear one. The rest of the
// record is changed by its PUT.
type customFieldsBody struct {
	CustomFields map[string]*string `json:"customFields"`
}

func (a *API) patchOrg(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in customFieldsBody
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	c := httpapi.Caller(r)
	fc, err := a.fields.PrepareFieldValues(r.Context(), c, "organization", id, in.CustomFields)
	if err != nil {
		return err
	}
	if err := fc.Apply(r.Context(), c); err != nil {
		return err
	}
	o, err := a.svc.GetOrganization(r.Context(), c, id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, o)
	return nil
}

func (a *API) patchSite(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in customFieldsBody
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	c := httpapi.Caller(r)
	fc, err := a.fields.PrepareFieldValues(r.Context(), c, "site", id, in.CustomFields)
	if err != nil {
		return err
	}
	if err := fc.Apply(r.Context(), c); err != nil {
		return err
	}
	x, err := a.svc.GetSite(r.Context(), c, id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}
