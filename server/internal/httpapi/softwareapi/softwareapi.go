// Package softwareapi serves the software catalog and its policies to the
// console (ADR-0028).
package softwareapi

import (
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net/http"
	"strconv"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/pkgsearch"
	"github.com/paulmataruso/easyrmm/server/internal/software"
)

// API serves the software catalog routes.
type API struct {
	svc *software.Service
	// officeOptions supplies the Office options; nil serves the embedded
	// fallback (ADR-0105).
	officeOptions func() office.Options
	// search and deviceSearch answer the package picker (ADR-0106).
	search       *pkgsearch.Service
	deviceSearch DeviceSearch
	limit        *auth.KeyedLimiter
	// index is the server's own package index (ADR-0112).
	index PackageIndex
	// managers repairs winget and Chocolatey on a computer (ADR-0112).
	managers     PackageManagersRepair
	repairLimit  *auth.KeyedLimiter
	indexLimit   *auth.KeyedLimiter
	refreshLimit *auth.KeyedLimiter
}

// New builds the API.
func New(svc *software.Service) *API { return &API{svc: svc} }

// Register mounts the routes. Every route requires a fully signed-in session;
// the service checks software.manage (software.view for a device's policies).
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/software/office/options", a.officeOptionsHandler)
	r("GET /api/v1/software/package-search", a.packageSearch)
	r("GET /api/v1/software/package-index", a.packageIndexStatus)
	r("POST /api/v1/software/package-index/refresh", a.refreshPackageIndex)
	r("POST /api/v1/devices/{id}/package-managers/repair", a.repairPackageManagers)
	r("GET /api/v1/settings/package-search", a.packageSearchSetting)
	r("PUT /api/v1/settings/package-search", a.setPackageSearchSetting)
	r("GET /api/v1/software/catalog", a.listEntries)
	r("POST /api/v1/software/catalog", a.createEntry)
	r("GET /api/v1/software/catalog/{id}", a.getEntry)
	r("PUT /api/v1/software/catalog/{id}", a.updateEntry)
	r("DELETE /api/v1/software/catalog/{id}", a.deleteEntry)
	r("POST /api/v1/software/packages", a.uploadPackage)
	r("DELETE /api/v1/software/packages/{id}", a.deletePackage)
	r("GET /api/v1/software/packages/{id}/download", a.downloadPackage)
	r("POST /api/v1/software/packages/{id}/deploy", a.deployPackage)
	r("GET /api/v1/software/packages/{id}/deployments", a.packageDeployments)
	r("GET /api/v1/software/policies", a.listPolicies)
	r("POST /api/v1/software/policies", a.createPolicy)
	r("PUT /api/v1/software/policies/{id}", a.updatePolicy)
	r("DELETE /api/v1/software/policies/{id}", a.deletePolicy)
	r("POST /api/v1/software/policies/{id}/apply", a.applyPolicy)
	r("GET /api/v1/software/devices/{id}/policies", a.devicePolicies)
	a.registerDeployments(r)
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

// uploadMeta is the "metadata" part of an upload.
type uploadMeta struct {
	OrganizationID uuid.UUID `json:"organizationId"`
	software.PackageMeta
}

// metaLimit bounds the metadata part of an upload.
const metaLimit = 64 << 10

// uploadPackage takes a multipart body with a "metadata" part (JSON) and then
// a "file" part, and streams the file to disk without holding it in memory
// (ADR-0092). The metadata comes first so that the file can be checked as it
// arrives.
func (a *API) uploadPackage(w http.ResponseWriter, r *http.Request) error {
	tooLarge := &httpapi.Error{Status: http.StatusRequestEntityTooLarge, Code: "package_too_large",
		Message: "The package is larger than 500 MB."}
	r.Body = http.MaxBytesReader(w, r.Body, software.MaxPackageSize+metaLimit+(1<<20))
	mt, params, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil || mt != "multipart/form-data" || params["boundary"] == "" {
		return &httpapi.Error{Status: http.StatusUnsupportedMediaType, Code: "unsupported_media_type",
			Message: "Send the package as multipart/form-data with a metadata part and a file part."}
	}
	mr, err := r.MultipartReader()
	if err != nil {
		return err
	}
	var meta *uploadMeta
	for {
		part, err := mr.NextPart()
		if errors.Is(err, io.EOF) {
			return apperr.Invalid("file", "Add the package's file.")
		}
		if err != nil {
			var big *http.MaxBytesError
			if errors.As(err, &big) {
				return tooLarge
			}
			return apperr.Invalid("file", "The upload could not be read.")
		}
		switch part.FormName() {
		case "metadata":
			raw, err := io.ReadAll(io.LimitReader(part, metaLimit+1))
			if err != nil || len(raw) > metaLimit {
				return apperr.Invalid("metadata", "The metadata could not be read.")
			}
			meta = &uploadMeta{}
			if err := json.Unmarshal(raw, meta); err != nil {
				return apperr.Invalid("metadata", "The metadata is not valid JSON.")
			}
		case "file":
			if meta == nil {
				return apperr.Invalid("metadata", "Send the metadata part before the file.")
			}
			meta.Filename = part.FileName()
			e, err := a.svc.UploadPackage(r.Context(), httpapi.Caller(r), meta.OrganizationID, part, meta.PackageMeta)
			var big *http.MaxBytesError
			if errors.Is(err, software.ErrPackageTooLarge) || errors.As(err, &big) {
				return tooLarge
			}
			if err != nil {
				return err
			}
			httpapi.WriteJSON(w, http.StatusCreated, e)
			return nil
		}
	}
}

func (a *API) deletePackage(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeletePackage(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusNoContent, nil)
	return nil
}

// downloadPackage gives a person the file. Agents download it from their own
// signed route (agentproto.PathSoftwarePackage).
func (a *API) downloadPackage(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	p, err := a.svc.DownloadPackage(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	defer func() { _ = p.Close() }()
	name := p.Entry.Identifier
	if p.Entry.VersionConstraint != "" {
		name += "-" + p.Entry.VersionConstraint
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": name + "." + p.Entry.InstallerType}))
	w.Header().Set("X-Checksum-Sha256", p.Entry.SHA256)
	w.Header().Set("Content-Length", strconv.FormatInt(p.Entry.FileSize, 10))
	_, err = io.Copy(w, p)
	return err
}

func (a *API) deployPackage(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in software.DeployInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	res, err := a.svc.Deploy(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, res)
	return nil
}

func (a *API) packageDeployments(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.Deployments(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[software.PackageDeployment]{Items: items})
	return nil
}
