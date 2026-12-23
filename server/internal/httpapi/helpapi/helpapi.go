// Package helpapi serves Get help (ADR-0121): the queue of requests, what
// operators do with them, and the settings that turn it on.
package helpapi

import (
	"net/http"
	"strconv"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/helpdesk"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// API serves the routes.
type API struct {
	svc *helpdesk.Service
}

// New builds the API.
func New(svc *helpdesk.Service) *API { return &API{svc: svc} }

const base = "/api/v1/help-requests"

// Register mounts the routes. Every route requires a fully signed-in session;
// the service checks the permissions.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET "+base, a.list)
	r("GET "+base+"/count", a.count)
	r("GET "+base+"/{id}", a.get)
	r("POST "+base+"/{id}/take", a.take)
	r("POST "+base+"/{id}/close", a.close)
	r("POST "+base+"/{id}/reopen", a.reopen)
	r("POST "+base+"/{id}/notes", a.note)
	r("GET "+base+"/{id}/screenshots/{shot}", a.screenshot)
	r("DELETE "+base+"/{id}/screenshots", a.deleteScreenshots)
	r("POST "+base+"/{id}/connect", a.ask)
	r("POST "+base+"/{id}/connect/unasked", a.unasked)
	r("GET /api/v1/organizations/{id}/help-settings", a.getSettings)
	r("PUT /api/v1/organizations/{id}/help-settings", a.putSettings)
	r("GET /api/v1/sites/{id}/help-settings", a.getSite)
	r("PUT /api/v1/sites/{id}/help-settings", a.putSite)
}

func (a *API) list(w http.ResponseWriter, r *http.Request) error {
	q := helpdesk.Query{State: r.URL.Query().Get("state"), Search: r.URL.Query().Get("search")}
	for name, into := range map[string]*uuid.UUID{"organizationId": &q.OrganizationID, "siteId": &q.SiteID, "deviceId": &q.DeviceID} {
		if v := r.URL.Query().Get(name); v != "" {
			id, err := uuid.Parse(v)
			if err != nil {
				return httpapi.BadRequest(name + " is not an ID.")
			}
			*into = id
		}
	}
	q.Mine, _ = strconv.ParseBool(r.URL.Query().Get("mine"))
	items, err := a.svc.List(r.Context(), httpapi.Caller(r), q)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"items": items})
	return nil
}

func (a *API) count(w http.ResponseWriter, r *http.Request) error {
	n, err := a.svc.OpenCount(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]int{"open": n})
	return nil
}

// detail answers one request after what was done to it.
func detail(w http.ResponseWriter, out *helpdesk.Detail, err error) error {
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) get(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.Get(r.Context(), httpapi.Caller(r), id)
	return detail(w, out, err)
}

func (a *API) take(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.Take(r.Context(), httpapi.Caller(r), id)
	return detail(w, out, err)
}

func (a *API) close(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Message string `json:"message"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.Close(r.Context(), httpapi.Caller(r), id, in.Message)
	return detail(w, out, err)
}

func (a *API) reopen(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.Reopen(r.Context(), httpapi.Caller(r), id)
	return detail(w, out, err)
}

func (a *API) note(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Note string `json:"note"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.Note(r.Context(), httpapi.Caller(r), id, in.Note)
	return detail(w, out, err)
}

func (a *API) screenshot(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	shot, err := uuid.Parse(r.PathValue("shot"))
	if err != nil {
		return httpapi.ErrNotFound
	}
	data, err := a.svc.Screenshot(r.Context(), httpapi.Caller(r), id, shot)
	if err != nil {
		return err
	}
	w.Header().Set("Content-Type", "image/jpeg")
	w.Header().Set("Content-Disposition", "inline")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	_, err = w.Write(data) //nolint:gosec // a JPEG this server encoded itself
	return err
}

func (a *API) deleteScreenshots(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.DeleteScreenshots(r.Context(), httpapi.Caller(r), id)
	return detail(w, out, err)
}

func (a *API) ask(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.Ask(r.Context(), httpapi.Caller(r), id)
	return detail(w, out, err)
}

func (a *API) unasked(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.Unasked(r.Context(), httpapi.Caller(r), id)
	return detail(w, out, err)
}

func (a *API) getSettings(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.GetSettings(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) putSettings(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in helpdesk.SettingsInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.SetSettings(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) getSite(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.GetSiteSettings(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) putSite(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Mode  string `json:"mode"`
		Label string `json:"label"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.SetSiteSettings(r.Context(), httpapi.Caller(r), id, in.Mode, in.Label)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}
