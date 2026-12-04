// Package logsettingsapi exposes the log settings that only the server uses
// (ADR-0060): retention, mode and quotas at the platform and per
// organization, the organizations' use of the store, and purging a device's
// logs.
package logsettingsapi

import (
	"errors"
	"net/http"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/logsettings"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// API serves the routes.
type API struct {
	svc   *logsettings.Service
	store logsettings.Store
}

// New builds the API; store may be nil where there is no log store.
func New(svc *logsettings.Service, store logsettings.Store) *API { return &API{svc: svc, store: store} }

// Register mounts the routes: settings and usage need settings.manage; an
// organization's settings can be read with org.view there; purging a device's
// logs needs org.manage in its organization.
func (a *API) Register(mux *http.ServeMux) {
	handle := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	handle("GET /api/v1/settings/logs", a.platform(a.getPlatform))
	handle("PUT /api/v1/settings/logs", a.platform(a.putPlatform))
	handle("GET /api/v1/logs/usage", a.platform(a.usage))
	handle("GET /api/v1/logs/space", a.platform(a.space))
	handle("DELETE /api/v1/logs/orphaned/{org}", a.platform(a.purgeOrphaned))
	handle("GET /api/v1/organizations/{org}/log-settings", a.getOrg)
	handle("PUT /api/v1/organizations/{org}/log-settings", a.putOrg)
	handle("DELETE /api/v1/devices/{id}/logs/purge", a.purge)
	handle("GET /api/v1/logs/scheduled-purges", a.scheduledPurges)
	handle("DELETE /api/v1/logs/scheduled-purges/{id}", a.cancelScheduledPurge)
}

func (a *API) platform(h httpapi.HandlerFunc) httpapi.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) error {
		if !httpapi.Can(r, rbac.PermSettingsManage, rbac.Resource{}) {
			return apperr.Forbidden()
		}
		return h(w, r)
	}
}

// platformView is the platform's settings with whether the store can be used.
type platformView struct {
	logsettings.Settings
	StoreReady bool `json:"storeReady"`
}

func (a *API) ready() bool { return a.store != nil && a.store.Ready() }

func (a *API) getPlatform(w http.ResponseWriter, r *http.Request) error {
	s, err := a.svc.Platform(r.Context())
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, platformView{Settings: s, StoreReady: a.ready()})
	return nil
}

func (a *API) putPlatform(w http.ResponseWriter, r *http.Request) error {
	var v logsettings.Values
	if err := httpapi.DecodeJSON(w, r, &v); err != nil {
		return err
	}
	s, err := a.svc.Put(r.Context(), httpapi.Actor(r), nil, v)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, platformView{Settings: s, StoreReady: a.ready()})
	return nil
}

func (a *API) usage(w http.ResponseWriter, r *http.Request) error {
	u, err := a.svc.Usage(r.Context(), a.store)
	if errors.Is(err, logstore.ErrUnavailable) {
		return apperr.Unavailable("logs_unavailable", "The log store is not available.")
	}
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[logsettings.OrganizationUsage]{Items: u})
	return nil
}

// purgeOrphaned deletes the logs of an organization the main database does not
// have: a super administrator's own act, never done by itself.
func (a *API) purgeOrphaned(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathUUID(r, "org")
	if err != nil {
		return err
	}
	res, err := a.svc.PurgeOrphaned(r.Context(), a.store, httpapi.Actor(r), org)
	if errors.Is(err, logstore.ErrUnavailable) {
		return apperr.Unavailable("logs_unavailable", "The log store is not available.")
	}
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, res)
	return nil
}

// space is the log store's room: the disk's size and free space, the floor,
// the size of the store and its cap, whether ingest is stopped, and the ballast.
func (a *API) space(w http.ResponseWriter, r *http.Request) error {
	if !a.ready() {
		return apperr.Unavailable("logs_unavailable", "The log store is not available.")
	}
	httpapi.WriteJSON(w, http.StatusOK, a.store.State(r.Context()))
	return nil
}

func (a *API) getOrg(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathUUID(r, "org")
	if err != nil {
		return err
	}
	if !httpapi.Can(r, rbac.PermOrgView, rbac.Org(org)) {
		return apperr.NotFound()
	}
	s, err := a.svc.Organization(r.Context(), org)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, s)
	return nil
}

func (a *API) putOrg(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathUUID(r, "org")
	if err != nil {
		return err
	}
	// Retention, mode and quotas are the platform's to set, for any
	// organization (a customer that wants a mode of its own asks its MSP).
	if !httpapi.Can(r, rbac.PermSettingsManage, rbac.Resource{}) {
		return apperr.Forbidden()
	}
	var v logsettings.Values
	if err := httpapi.DecodeJSON(w, r, &v); err != nil {
		return err
	}
	s, err := a.svc.Put(r.Context(), httpapi.Actor(r), &org, v)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, s)
	return nil
}

func (a *API) purge(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	org, _, name, err := a.svc.DeviceOrganization(r.Context(), id)
	if err != nil {
		return err
	}
	if !httpapi.Can(r, rbac.PermOrgManage, rbac.Org(org)) {
		return apperr.NotFound()
	}
	res, err := a.svc.PurgeDevice(r.Context(), a.store, httpapi.Actor(r), id, org, name)
	if errors.Is(err, logstore.ErrUnavailable) {
		return apperr.Unavailable("logs_unavailable", "The log store is not available.")
	}
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, res)
	return nil
}

// scheduledPurges lists the waiting purges of a moved device's earlier logs
// that the caller may cancel, for one device with ?deviceId=.
func (a *API) scheduledPurges(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.QueryID(r, "deviceId")
	if err != nil {
		return err
	}
	items, err := a.svc.ScheduledPurges(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[logsettings.ScheduledPurge]{Items: items})
	return nil
}

func (a *API) cancelScheduledPurge(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.CancelScheduledPurge(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}
