package softwareapi

import (
	"context"
	"net/http"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/pkgsearch"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// DeviceSearch answers a package search on a device (WP-S2). device is
// uuid.Nil when the caller named none: the implementation chooses one.
type DeviceSearch func(ctx context.Context, c access.Caller, source, q string, device uuid.UUID) (*pkgsearch.Response, error)

// A search on a computer is a job on a real computer: one person may start 30
// a minute (ADR-0105 section 3.5).
const (
	deviceSearchBurst   = 30
	deviceSearchEvery   = 2 * time.Second
	deviceSearchCallers = 10000
)

var errTooManySearches = &httpapi.Error{Status: http.StatusTooManyRequests, Code: "rate_limited",
	Message: "You are searching too fast. Wait a moment and try again.", RetryAfter: deviceSearchEvery}

// UsePackageSearch sets the server-side Chocolatey lookup (ADR-0106).
func (a *API) UsePackageSearch(s *pkgsearch.Service) { a.search = s }

// UseDeviceSearch sets the search on a device, for apt, dnf, winget and
// private Chocolatey feeds, and for any search that names a device.
func (a *API) UseDeviceSearch(f DeviceSearch) {
	a.deviceSearch = f
	a.limit = auth.NewKeyedLimiter(deviceSearchEvery, deviceSearchBurst, deviceSearchCallers)
}

// packageSearch serves GET /api/v1/software/package-search?source=&q=&deviceId=
// (ADR-0106 section 3.5). It needs software.manage somewhere. The answer is
// a pkgsearch.Response for every source and route. The term is not logged
// and no audit row is written: it is a read.
func (a *API) packageSearch(w http.ResponseWriter, r *http.Request) error {
	c := httpapi.Caller(r)
	if !c.CanAnywhere(rbac.PermSoftwareManage) {
		return apperr.Forbidden()
	}
	q := r.URL.Query()
	source := q.Get("source")
	switch source {
	case pkgsearch.SourceChoco, pkgsearch.SourceWinget, pkgsearch.SourceApt, pkgsearch.SourceDnf:
	default:
		return apperr.Invalid("source", "Use choco, winget, apt or dnf.")
	}
	term, err := pkgsearch.ValidTerm(q.Get("q"))
	if err != nil {
		return err
	}
	var device uuid.UUID
	if s := q.Get("deviceId"); s != "" {
		if device, err = uuid.Parse(s); err != nil {
			return apperr.Invalid("deviceId", "That is not a computer's ID.")
		}
	}
	var out *pkgsearch.Response
	switch {
	case source == pkgsearch.SourceChoco && device == uuid.Nil && a.search != nil:
		out, err = a.search.Search(r.Context(), c.Actor.ID.String(), term)
	case a.deviceSearch != nil:
		// Each search on a computer is a job there: 30 a minute a person.
		if !a.limit.Allow(c.Actor.ID.String()) {
			return errTooManySearches
		}
		out, err = a.deviceSearch(r.Context(), c, source, term, device)
	default:
		return apperr.Invalid("source", "Searching this source needs a computer, and that is not available here.")
	}
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

// PackageSearchSetting is the answer of the setting's routes.
type PackageSearchSetting struct {
	Enabled bool `json:"enabled"`
}

// packageSearchSetting serves GET /api/v1/settings/package-search.
func (a *API) packageSearchSetting(w http.ResponseWriter, r *http.Request) error {
	if !httpapi.Can(r, rbac.PermSettingsManage, rbac.Resource{}) {
		return apperr.Forbidden()
	}
	on, err := a.svc.PackageSearchEnabled(r.Context())
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, PackageSearchSetting{Enabled: on})
	return nil
}

// setPackageSearchSetting serves PUT /api/v1/settings/package-search.
func (a *API) setPackageSearchSetting(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		Enabled *bool `json:"enabled"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if in.Enabled == nil {
		return apperr.Invalid("enabled", "Say whether lookups are on.")
	}
	if err := a.svc.SetPackageSearchEnabled(r.Context(), httpapi.Caller(r), *in.Enabled); err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, PackageSearchSetting{Enabled: *in.Enabled})
	return nil
}
