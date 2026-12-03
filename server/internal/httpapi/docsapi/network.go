package docsapi

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

func (a *API) registerNetwork(r func(string, httpapi.HandlerFunc)) {
	r("GET /api/v1/organizations/{id}/vlans", a.listVLANs)
	r("POST /api/v1/organizations/{id}/vlans", a.createVLAN)
	r("PUT /api/v1/vlans/{id}", a.updateVLAN)
	r("DELETE /api/v1/vlans/{id}", a.deleteVLAN)

	r("GET /api/v1/organizations/{id}/subnets", a.listSubnets)
	r("POST /api/v1/organizations/{id}/subnets", a.createSubnet)
	r("PUT /api/v1/subnets/{id}", a.updateSubnet)
	r("DELETE /api/v1/subnets/{id}", a.deleteSubnet)
	r("GET /api/v1/subnets/{id}/devices", a.subnetDevices)

	r("GET /api/v1/organizations/{id}/ip-assignments", a.listAssignments)
	r("POST /api/v1/organizations/{id}/ip-assignments", a.createAssignment)
	r("PUT /api/v1/ip-assignments/{id}", a.updateAssignment)
	r("DELETE /api/v1/ip-assignments/{id}", a.deleteAssignment)

	r("GET /api/v1/organizations/{id}/internet-connections", a.listConnections)
	r("PUT /api/v1/assets/{id}/internet-connection", a.setConnection)
}

// orgAndSite reads the organization in the path and the optional siteId.
func orgAndSite(r *http.Request) (uuid.UUID, *uuid.UUID, error) {
	org, err := httpapi.PathID(r)
	if err != nil {
		return uuid.Nil, nil, err
	}
	site, err := httpapi.QueryID(r, "siteId")
	return org, optID(site), err
}

// optID is nil for the zero ID QueryID gives when the parameter is absent.
func optID(id uuid.UUID) *uuid.UUID {
	if id == uuid.Nil {
		return nil
	}
	return &id
}

func (a *API) listVLANs(w http.ResponseWriter, r *http.Request) error {
	org, site, err := orgAndSite(r)
	if err != nil {
		return err
	}
	items, err := a.svc.ListVLANs(r.Context(), httpapi.Caller(r), org, site)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[docs.VLAN]{Items: items})
	return nil
}

func (a *API) createVLAN(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in docs.VLANInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.CreateVLAN(r.Context(), httpapi.Caller(r), org, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, x)
	return nil
}

func (a *API) updateVLAN(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in docs.VLANInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.UpdateVLAN(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *API) deleteVLAN(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteVLAN(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) listSubnets(w http.ResponseWriter, r *http.Request) error {
	org, site, err := orgAndSite(r)
	if err != nil {
		return err
	}
	items, err := a.svc.ListSubnets(r.Context(), httpapi.Caller(r), org, site)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[docs.Subnet]{Items: items})
	return nil
}

func (a *API) createSubnet(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in docs.SubnetInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.CreateSubnet(r.Context(), httpapi.Caller(r), org, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, x)
	return nil
}

func (a *API) updateSubnet(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in docs.SubnetInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.UpdateSubnet(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *API) deleteSubnet(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteSubnet(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) subnetDevices(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.SubnetDevices(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[docs.SubnetDevice]{Items: items})
	return nil
}

func (a *API) listAssignments(w http.ResponseWriter, r *http.Request) error {
	org, site, err := orgAndSite(r)
	if err != nil {
		return err
	}
	subnet, err := httpapi.QueryID(r, "subnetId")
	if err != nil {
		return err
	}
	items, err := a.svc.ListAssignments(r.Context(), httpapi.Caller(r), org, site, optID(subnet))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[docs.Assignment]{Items: items})
	return nil
}

func (a *API) createAssignment(w http.ResponseWriter, r *http.Request) error {
	var in docs.AssignmentInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.CreateAssignment(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, x)
	return nil
}

func (a *API) updateAssignment(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in docs.AssignmentInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.UpdateAssignment(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *API) deleteAssignment(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteAssignment(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) listConnections(w http.ResponseWriter, r *http.Request) error {
	org, site, err := orgAndSite(r)
	if err != nil {
		return err
	}
	items, err := a.svc.ListConnections(r.Context(), httpapi.Caller(r), org, site)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[docs.Connection]{Items: items})
	return nil
}

func (a *API) setConnection(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in docs.ConnectionInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.SetConnection(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}
