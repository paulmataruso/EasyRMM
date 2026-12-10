// Package winutilapi exposes the WinUtil items (ADR-0107) to the console: the pinned catalog, what is known of a computer's
// items, and the runs that apply, undo or check them.
package winutilapi

import (
	"net/http"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winutil"
)

// API serves the WinUtil routes.
type API struct {
	svc *winutil.Service
}

// New builds the API.
func New(svc *winutil.Service) *API { return &API{svc: svc} }

// Register mounts the routes. Each requires a fully signed-in session.
func (a *API) Register(mux *http.ServeMux) {
	mux.Handle("GET /api/v1/winutil/catalog", httpapi.RequireActive(httpapi.Handle(a.catalog)))
	mux.Handle("GET /api/v1/devices/{id}/winutil", httpapi.RequireActive(httpapi.Handle(a.state)))
	mux.Handle("POST /api/v1/devices/{id}/winutil/runs", httpapi.RequireActive(httpapi.Handle(a.run)))
	mux.Handle("POST /api/v1/devices/{id}/winutil/apps", httpapi.RequireActive(httpapi.Handle(a.apps)))
}

// catalogBody is the console's whole catalog.
type catalogBody struct {
	Catalog string              `json:"catalog"`
	Commit  string              `json:"commit"`
	Items   []*winutil.Item     `json:"items"`
	Apps    []winutil.App       `json:"apps"`
	Omitted []winutil.Omitted   `json:"omitted"`
	Presets map[string][]string `json:"presets"`
	Tabs    []tabBody           `json:"tabs"`
}

type tabBody struct {
	ID    string `json:"id"`
	Label string `json:"label"`
}

// catalog serves the pinned catalog. It holds nothing about any computer, so any signed-in person who may see a device
// somewhere may read it.
func (a *API) catalog(w http.ResponseWriter, r *http.Request) error {
	if !httpapi.Caller(r).CanAnywhere(rbac.PermDeviceView) {
		return apperr.Forbidden()
	}
	if len(r.URL.Query()) > 0 {
		return apperr.Invalid("query", "This request takes no parameters.")
	}
	c := a.svc.Catalog()
	httpapi.WriteJSON(w, http.StatusOK, catalogBody{
		Catalog: c.Upstream.Tag, Commit: c.Upstream.Commit, Items: c.Items, Apps: c.Apps, Omitted: c.Omitted, Presets: c.Presets,
		Tabs: []tabBody{
			{winutil.TabTweaks, "Tweaks"}, {winutil.TabToggles, "Toggles"}, {winutil.TabFeatures, "Features"},
			{winutil.TabFixes, "Fixes"}, {winutil.TabDebloat, "Debloat"}, {winutil.TabDNS, "DNS"},
		},
	})
	return nil
}

func (a *API) state(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	st, err := a.svc.State(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, st)
	return nil
}

// run starts a job and answers 202 with it.
func (a *API) run(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in winutil.RunInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	j, err := a.svc.Run(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, j)
	return nil
}

// apps starts one package job for each application and answers 202 with the jobs.
func (a *API) apps(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in winutil.AppsInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	js, err := a.svc.InstallApps(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	if js == nil {
		js = []*jobs.Job{}
	}
	httpapi.WriteJSON(w, http.StatusAccepted, map[string]any{"jobs": js})
	return nil
}
