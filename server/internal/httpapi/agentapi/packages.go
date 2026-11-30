package agentapi

import (
	"context"
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/software"
)

// Packages serves private software packages to agents (ADR-0092);
// *software.Service does.
type Packages interface {
	ServePackage(ctx context.Context, deviceID, packageID uuid.UUID) (*software.Package, error)
}

// WithPackages serves private packages at agentproto.PathSoftwarePackage.
// Without it the route answers 404.
func (a *API) WithPackages(p Packages) *API {
	a.packages = p
	return a
}

// downloadPackage streams a private package to the device that is asked to
// install it. The request is signed, so the device is known; the service
// serves it only a package of its own organization.
func (a *API) downloadSoftwarePackage(w http.ResponseWriter, r *http.Request, d *agents.Device, _ []byte) error {
	if a.packages == nil || d.Retired {
		return httpapi.ErrNotFound
	}
	id, err := uuid.Parse(r.PathValue("id"))
	if err != nil {
		return httpapi.ErrNotFound
	}
	p, err := a.packages.ServePackage(r.Context(), d.ID, id)
	if err != nil {
		return err
	}
	defer func() { _ = p.Close() }()
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("X-Checksum-Sha256", p.Entry.SHA256)
	http.ServeContent(w, r, "", p.Entry.UpdatedAt, p)
	return nil
}
