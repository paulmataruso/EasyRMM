package softwareapi

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/software"
)

// registerDeployments mounts the Office deployment routes and the install-on-check-in list. The service checks
// software.manage on the deployment's scope for every one of them.
func (a *API) registerDeployments(r func(string, httpapi.HandlerFunc)) {
	r("GET /api/v1/software/office/deployments", a.listDeployments)
	r("POST /api/v1/software/office/deployments", a.createDeployment)
	r("GET /api/v1/software/office/deployments/{id}", a.getDeployment)
	r("PUT /api/v1/software/office/deployments/{id}", a.updateDeployment)
	r("DELETE /api/v1/software/office/deployments/{id}", a.deleteDeployment)
	r("GET /api/v1/software/office/deployments/{id}/devices", a.deploymentDevices)
	r("POST /api/v1/software/office/deployments/{id}/install", a.installDeployment)
	r("POST /api/v1/software/office/deployments/{id}/prepare", a.prepareDeployment)
	r("GET /api/v1/software/autoinstall", a.autoInstallList)
}

// deploymentBody is a deployment's input with the organization it is for.
type deploymentBody struct {
	OrganizationID uuid.UUID `json:"organizationId"`
	software.DeploymentInput
}

func (a *API) listDeployments(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.QueryID(r, "organizationId")
	if err != nil {
		return err
	}
	items, err := a.svc.ListDeployments(r.Context(), httpapi.Caller(r), org)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[*software.Deployment]{Items: items})
	return nil
}

func (a *API) createDeployment(w http.ResponseWriter, r *http.Request) error {
	var in deploymentBody
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.CreateDeployment(r.Context(), httpapi.Caller(r), in.OrganizationID, in.DeploymentInput)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, out)
	return nil
}

func (a *API) getDeployment(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.GetDeployment(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) updateDeployment(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in software.DeploymentInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.UpdateDeployment(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) deleteDeployment(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteDeployment(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusNoContent, nil)
	return nil
}

func (a *API) deploymentDevices(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.DeploymentDevices(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[software.DeploymentDevice]{Items: items})
	return nil
}

func (a *API) prepareDeployment(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.PrepareDeployment(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

// installBody names the computers to install on; none means every computer of the deployment's scope.
type installBody struct {
	DeviceIDs []uuid.UUID `json:"deviceIds"`
}

func (a *API) installDeployment(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in installBody
	if r.ContentLength != 0 {
		if err := httpapi.DecodeJSON(w, r, &in); err != nil {
			return err
		}
	}
	out, err := a.svc.InstallDeployment(r.Context(), httpapi.Caller(r), id, in.DeviceIDs)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) autoInstallList(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.QueryID(r, "organizationId")
	if err != nil {
		return err
	}
	site, err := httpapi.QueryID(r, "siteId")
	if err != nil {
		return err
	}
	group, err := httpapi.QueryID(r, "groupId")
	if err != nil {
		return err
	}
	var sp, gp *uuid.UUID
	if site != uuid.Nil {
		sp = &site
	}
	if group != uuid.Nil {
		gp = &group
	}
	items, err := a.svc.AutoInstallList(r.Context(), httpapi.Caller(r), org, sp, gp)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[software.AutoInstallItem]{Items: items})
	return nil
}
