// Package inventoryapi exposes device inventory, metrics and the fleet
// software search to the console (ADR-0018).
package inventoryapi

import (
	"net/http"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/inventory"
)

// API serves the inventory routes.
type API struct {
	svc *inventory.Service
}

// New builds the API.
func New(svc *inventory.Service) *API { return &API{svc: svc} }

// Register mounts the routes. Every route requires a fully signed-in session.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/devices/{id}/inventory", a.device)
	r("GET /api/v1/devices/{id}/software", a.deviceSoftware)
	r("GET /api/v1/devices/{id}/metrics", a.history)
	r("GET /api/v1/devices/{id}/inventory/history", a.changes)
	r("GET /api/v1/software", a.search)
	r("GET /api/v1/software/devices", a.softwareDevices)
}

func (a *API) device(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.Get(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) deviceSoftware(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.Software(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[agentproto.Package]{Items: items})
	return nil
}

func (a *API) history(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	rng := r.URL.Query().Get("range")
	if rng == "" {
		rng = "24h"
	}
	out, err := a.svc.History(r.Context(), httpapi.Caller(r), id, rng)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) search(w http.ResponseWriter, r *http.Request) error {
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
	out, err := a.svc.SearchSoftware(r.Context(), httpapi.Caller(r), inventory.SoftwareQuery{
		Search: r.URL.Query().Get("q"), OrganizationID: org, SiteID: site, GroupID: group,
	})
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) softwareDevices(w http.ResponseWriter, r *http.Request) error {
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
	q := r.URL.Query()
	query := inventory.SoftwareDevicesQuery{Name: q.Get("name"), OrganizationID: org, SiteID: site, GroupID: group}
	if q.Has("version") {
		v := q.Get("version")
		query.Version = &v
	}
	items, err := a.svc.SoftwareDevices(r.Context(), httpapi.Caller(r), query)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[inventory.SoftwareDevice]{Items: items})
	return nil
}

// changes lists what changed in a device's inventory: ?since= (RFC 3339)
// and ?limit=.
func (a *API) changes(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	limit, err := httpapi.QueryCount(r, "limit", 200, 1, inventory.MaxHistoryPage)
	if err != nil {
		return err
	}
	var since time.Time
	if v := r.URL.Query().Get("since"); v != "" {
		if since, err = time.Parse(time.RFC3339, v); err != nil {
			return apperr.Invalid("since", "must be a time such as 2026-11-23T10:00:00Z")
		}
	}
	items, err := a.svc.GetHistory(r.Context(), httpapi.Caller(r), id, since, limit)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[inventory.Change]{Items: items})
	return nil
}
