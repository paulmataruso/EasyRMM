package softwareapi

import (
	"context"
	"net/http"
	"strconv"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/pkgindex"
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

// PackageIndex is the server's own package index (ADR-0107): it answers
// searches in milliseconds and is refreshed daily and on request.
type PackageIndex interface {
	Search(ctx context.Context, c access.Caller, source, q string, device uuid.UUID) (*pkgindex.Answer, bool, error)
	RefreshNow(ctx context.Context, c access.Caller) error
	Status(ctx context.Context) (pkgindex.Status, error)
}

// A person's index searches are cheap, and a person types fast.
const (
	indexSearchBurst = 60
	indexSearchEvery = 250 * time.Millisecond
)

// UsePackageIndex sets the package index, which answers before any lookup out
// or search on a computer.
func (a *API) UsePackageIndex(i PackageIndex) {
	a.index = i
	a.indexLimit = auth.NewKeyedLimiter(indexSearchEvery, indexSearchBurst, deviceSearchCallers)
	a.refreshLimit = auth.NewKeyedLimiter(time.Minute, 3, deviceSearchCallers)
}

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
	// The index first: milliseconds, no computer, no call out. via=device asks
	// for a search on the named computer instead (private feeds, its own lists).
	if a.index != nil && q.Get("via") != "device" {
		if !a.indexLimit.Allow(c.Actor.ID.String()) {
			return errTooManySearches
		}
		ans, ok, err := a.index.Search(r.Context(), c, source, term, device)
		if err != nil {
			return err
		}
		if ok {
			out := &pkgsearch.Response{Results: make([]pkgsearch.Result, 0, len(ans.Hits)), Via: pkgsearch.ViaIndex,
				Truncated: ans.Truncated, Release: ans.Release}
			for _, h := range ans.Hits {
				out.Results = append(out.Results, pkgsearch.Result{ID: h.ID, Name: h.Name, Version: h.Version, Summary: h.Summary, Source: source})
			}
			if ans.IndexedAt != nil {
				out.IndexedAt = ans.IndexedAt.UTC().Format(time.RFC3339)
			}
			if ans.Truncated {
				out.Note = "Showing the first " + strconv.Itoa(pkgindex.MaxResults) + " matches. Type more to narrow them."
			}
			w.Header().Set("Cache-Control", "no-store")
			httpapi.WriteJSON(w, http.StatusOK, out)
			return nil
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

// PackageIndexIndex is one index in the package index's status.
type PackageIndexIndex struct {
	Source    string `json:"source"`
	Release   string `json:"release"`
	Rows      int    `json:"rows"`
	FetchedAt string `json:"fetchedAt,omitempty"`
	CheckedAt string `json:"checkedAt,omitempty"`
	Error     string `json:"error,omitempty"`
}

// PackageIndexStatus is the answer of GET /api/v1/software/package-index.
type PackageIndexStatus struct {
	// Enabled is false when the instance switch for lookups from this server is off.
	Enabled    bool                `json:"enabled"`
	Refreshing bool                `json:"refreshing"`
	Indexes    []PackageIndexIndex `json:"indexes"`
}

// packageIndexStatus serves GET /api/v1/software/package-index (software.manage somewhere).
func (a *API) packageIndexStatus(w http.ResponseWriter, r *http.Request) error {
	if !httpapi.Caller(r).CanAnywhere(rbac.PermSoftwareManage) {
		return apperr.Forbidden()
	}
	if a.index == nil {
		return apperr.Unavailable("index_unavailable", "The package index is not available here.")
	}
	st, err := a.index.Status(r.Context())
	if err != nil {
		return err
	}
	out := PackageIndexStatus{Enabled: st.Enabled, Refreshing: st.Refreshing, Indexes: []PackageIndexIndex{}}
	ts := func(t *time.Time) string {
		if t == nil {
			return ""
		}
		return t.UTC().Format(time.RFC3339)
	}
	for _, i := range st.Indexes {
		out.Indexes = append(out.Indexes, PackageIndexIndex{Source: i.Source, Release: i.Release, Rows: i.Rows,
			FetchedAt: ts(i.FetchedAt), CheckedAt: ts(i.CheckedAt), Error: i.Error})
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

// refreshPackageIndex serves POST /api/v1/software/package-index/refresh: it
// starts a refresh of every index and answers 202 at once. It needs
// software.manage, is audited, and a person may start it three times a minute
// at most.
func (a *API) refreshPackageIndex(w http.ResponseWriter, r *http.Request) error {
	c := httpapi.Caller(r)
	if !c.CanAnywhere(rbac.PermSoftwareManage) {
		return apperr.Forbidden()
	}
	if a.index == nil {
		return apperr.Unavailable("index_unavailable", "The package index is not available here.")
	}
	if !a.refreshLimit.Allow(c.Actor.ID.String()) {
		return apperr.TooMany("refresh_rate", "The package index was refreshed a moment ago. Wait a minute.", time.Minute)
	}
	if err := a.index.RefreshNow(r.Context(), c); err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, map[string]bool{"started": true})
	return nil
}

// PackageManagersRepair makes a Windows computer ensure winget and Chocolatey
// work (ADR-0107).
type PackageManagersRepair interface {
	Repair(ctx context.Context, c access.Caller, device uuid.UUID) error
}

// UsePackageManagers sets the repair of the package managers.
func (a *API) UsePackageManagers(m PackageManagersRepair) {
	a.managers = m
	a.repairLimit = auth.NewKeyedLimiter(time.Minute, 5, deviceSearchCallers)
}

// repairPackageManagers serves POST /api/v1/devices/{id}/package-managers/repair:
// the device page's Repair button for winget and Chocolatey. It queues the
// "ensure package managers" step on the computer and answers 202. The caller
// needs software.manage on the computer (the job's own check); the job is
// recorded in the audit log.
func (a *API) repairPackageManagers(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if a.managers == nil {
		return apperr.Unavailable("managers_unavailable", "Repairing the package managers is not available here.")
	}
	if !a.repairLimit.Allow(httpapi.Caller(r).Actor.ID.String()) {
		return apperr.TooMany("repair_rate", "Wait a minute before repairing again.", time.Minute)
	}
	if err := a.managers.Repair(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, map[string]bool{"started": true})
	return nil
}
