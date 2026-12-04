package jobsapi

import (
	"net/http"
	"strconv"
	"strings"

	"github.com/paulmataruso/easyrmm/internal/eventrules"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The event viewer's presets, saved searches, exports and files (ADR-0068,
// slices 2 and 5).

func (a *API) registerEventlogFiles(r func(string, httpapi.HandlerFunc)) {
	r("GET /api/v1/eventlog/presets", a.eventlogPresets)
	r("GET /api/v1/eventlog/saved-searches", a.listSavedSearches)
	r("POST /api/v1/eventlog/saved-searches", a.createSavedSearch)
	r("DELETE /api/v1/eventlog/saved-searches/{id}", a.deleteSavedSearch)
	r("GET /api/v1/job-runs/{id}/eventlog/export", a.eventlogExport)
	r("GET /api/v1/eventlog-files/{id}/download", a.eventlogFileDownload)
	r("GET /api/v1/settings/eventlog-files", a.eventlogFilesLimit)
	r("PUT /api/v1/settings/eventlog-files", a.setEventlogFilesLimit)
}

func (a *API) eventlogPresets(w http.ResponseWriter, _ *http.Request) error {
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"items": eventrules.Presets()})
	return nil
}

func (a *API) listSavedSearches(w http.ResponseWriter, r *http.Request) error {
	items, err := a.svc.ListSavedSearches(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"items": items})
	return nil
}

func (a *API) createSavedSearch(w http.ResponseWriter, r *http.Request) error {
	var in jobs.SavedSearchRequest
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	v, err := a.svc.CreateSavedSearch(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, v)
	return nil
}

func (a *API) deleteSavedSearch(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteSavedSearch(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// serve writes a download: as an attachment only, never cached, never
// rendered.
func serve(w http.ResponseWriter, f *jobs.FileDownload) error {
	h := w.Header()
	h.Set("Content-Type", f.ContentType)
	h.Set("Content-Disposition", `attachment; filename="`+strings.NewReplacer(`"`, "", `\`, "", "\r", "", "\n", "").Replace(f.Filename)+`"`)
	h.Set("Cache-Control", "no-store")
	h.Set("X-Content-Type-Options", "nosniff")
	if f.Length >= 0 {
		h.Set("Content-Length", strconv.FormatInt(f.Length, 10))
	}
	w.WriteHeader(http.StatusOK)
	return f.Stream(w)
}

// eventlogExport serves the events of a run's result as CSV or JSON lines, all
// of them or those named in records ("Log:123,Log:124").
func (a *API) eventlogExport(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var selected []string
	if v := r.URL.Query().Get("records"); v != "" {
		selected = strings.Split(v, ",")
		if len(selected) > eventrules.PageEvents*50 {
			return apperr.Invalid("records", "Too many events are named.")
		}
	}
	f, err := a.svc.ExportEventlogResult(r.Context(), httpapi.Caller(r), id, r.URL.Query().Get("format"), selected)
	if err != nil {
		return err
	}
	return serve(w, f)
}

// eventlogFileDownload serves a file a run handed back.
func (a *API) eventlogFileDownload(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	f, err := a.svc.DownloadEventlogFile(r.Context(), httpapi.Caller(r), id, r.URL.Query().Get("format"))
	if err != nil {
		return err
	}
	return serve(w, f)
}

type filesLimit struct {
	Used  int64 `json:"used"`
	Limit int64 `json:"limit"`
}

func (a *API) eventlogFilesLimit(w http.ResponseWriter, r *http.Request) error {
	if !httpapi.Can(r, rbac.PermSettingsManage, rbac.Resource{}) {
		return apperr.Forbidden()
	}
	used, limit, err := a.svc.FilesUsage(r.Context())
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, filesLimit{Used: used, Limit: limit})
	return nil
}

func (a *API) setEventlogFilesLimit(w http.ResponseWriter, r *http.Request) error {
	if !httpapi.Can(r, rbac.PermSettingsManage, rbac.Resource{}) {
		return apperr.Forbidden()
	}
	var in struct {
		Limit int64 `json:"limit"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.svc.SetFilesLimit(r.Context(), httpapi.Caller(r).Actor.ID, in.Limit); err != nil {
		return err
	}
	return a.eventlogFilesLimit(w, r)
}
