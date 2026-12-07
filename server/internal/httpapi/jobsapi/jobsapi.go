// Package jobsapi exposes the script library and jobs to the console
// (ADR-0017).
package jobsapi

import (
	"net/http"
	"strconv"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/scriptlib"
)

// How often one person may download a job's output archive (ADR-0064): six
// at once, then one every 10 seconds, so up to 11 in the first minute and
// six a minute after that. Each archive appends up to 500 audit records
// under the audit chain's lock. The limit is kept by each server process,
// in memory: a restart starts it again, and each of several servers keeps
// its own.
const (
	zipBurst = 6
	zipEvery = 10 * time.Second
	// zipCallers bounds the people the limit remembers.
	zipCallers = 10000
)

// errTooManyZips answers an archive beyond the limit, with Retry-After.
var errTooManyZips = &httpapi.Error{Status: http.StatusTooManyRequests, Code: "rate_limited",
	Message: "You have downloaded several jobs' output in the last minute. Wait a few seconds and try again.", RetryAfter: zipEvery}

// API serves the script and job routes.
type API struct {
	svc      *jobs.Service
	zips     *auth.KeyedLimiter
	searches *auth.KeyedLimiter
	sessions *httpapi.Sessions
}

// New builds the API; sessions asks for the step-up that a download of
// output needs (ADR-0063).
func New(svc *jobs.Service, sessions *httpapi.Sessions) *API {
	return &API{svc: svc, zips: auth.NewKeyedLimiter(zipEvery, zipBurst, zipCallers), searches: newSearchLimiter(), sessions: sessions}
}

// Register mounts the routes. Every route requires a fully signed-in session.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/scripts", a.listScripts)
	r("GET /api/v1/script-categories", a.scriptCategories)
	r("POST /api/v1/scripts", a.createScript)
	r("GET /api/v1/scripts/{id}", a.getScript)
	r("PATCH /api/v1/scripts/{id}", a.updateScript)
	r("PUT /api/v1/scripts/{id}/favorite", a.favoriteScript)
	r("DELETE /api/v1/scripts/{id}/favorite", a.unfavoriteScript)
	r("DELETE /api/v1/scripts/{id}", a.deleteScript)
	r("GET /api/v1/jobs", a.listJobs)
	r("POST /api/v1/jobs", a.createJob)
	r("POST /api/v1/jobs/software", a.createSoftwareJob)
	r("POST /api/v1/jobs/software/office-check", a.checkOfficeDevices)
	r("GET /api/v1/software/package-search/device", a.deviceSearch)
	r("POST /api/v1/jobs/hardening", a.createHardeningJob)
	r("GET /api/v1/devices/{id}/hardening", a.deviceHardening)
	r("GET /api/v1/devices/{id}/script-runs", a.deviceScriptRuns)
	r("GET /api/v1/devices/{id}/hardening/guards", a.hardeningGuards)
	r("POST /api/v1/devices/{id}/hardening/guard/keep", a.keepHardeningGuard)
	r("GET /api/v1/hardening/windows/catalog", a.windowsCatalog)
	r("GET /api/v1/hardening/windows/fleet", a.windowsFleet)
	r("POST /api/v1/devices/{id}/winmod/{action}", a.runWinmod)
	r("GET /api/v1/winmod/runs/{id}", a.winmodResult)
	r("GET /api/v1/jobs/{id}", a.getJob)
	r("GET /api/v1/jobs/{id}/arguments", a.jobArguments)
	r("GET /api/v1/jobs/{id}/output.zip", a.jobOutputZip)
	r("GET /api/v1/jobs/{id}/runs.csv", a.jobResultsCSV)
	r("POST /api/v1/jobs/{id}/cancel", a.cancelJob)
	r("GET /api/v1/job-runs", a.listRuns)
	r("GET /api/v1/job-runs/{id}", a.getRun)
	r("GET /api/v1/job-runs/{id}/output", a.runOutput)
	r("GET /api/v1/job-runs/{id}/live-output", a.runLiveOutput)
	r("DELETE /api/v1/job-runs/{id}/output", a.removeRunOutput)
	r("POST /api/v1/job-runs/{id}/cancel", a.cancelRun)
	r("POST /api/v1/devices/{id}/registry/query", a.registryQuery)
	r("POST /api/v1/devices/{id}/registry/change", a.registryChange)
	r("GET /api/v1/devices/{id}/registry/changes", a.registryChanges)
	r("POST /api/v1/job-runs/{id}/registry/undo", a.registryUndo)
	r("POST /api/v1/job-targets/preview", a.previewTargets)
	r("POST /api/v1/registry/bulk-change", a.registryBulkChange)
	r("POST /api/v1/jobs/{id}/registry/undo-all", a.registryUndoAll)
	r("POST /api/v1/registry/masked/{id}/reveal", a.registryReveal)
	r("POST /api/v1/jobs/{id}/registry/remove-data", a.registryRemoveData)
	r("POST /api/v1/devices/{id}/registry/import/preview", a.registryImportPreview)
	r("POST /api/v1/devices/{id}/registry/import", a.registryImport)
	r("GET /api/v1/job-runs/{id}/result", a.runResult)
	r("GET /api/v1/job-runs/{id}/export", a.registryExport)
	r("POST /api/v1/devices/{id}/eventlog", a.eventlogQuery)
	r("GET /api/v1/job-runs/{id}/eventlog", a.eventlogResult)
	r("POST /api/v1/devices/{id}/eventlog/manage", a.eventlogManage)
	a.registerEventlogFiles(r)
}

func (a *API) listScripts(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.QueryID(r, "organizationId")
	if err != nil {
		return err
	}
	site, err := httpapi.QueryID(r, "siteId")
	if err != nil {
		return err
	}
	device, err := httpapi.QueryID(r, "deviceId")
	if err != nil {
		return err
	}
	group, err := httpapi.QueryID(r, "groupId")
	if err != nil {
		return err
	}
	q := r.URL.Query()
	items, err := a.svc.ListScripts(r.Context(), httpapi.Caller(r), jobs.ScriptQuery{
		OrganizationID: org, SiteID: site, DeviceID: device, GroupID: group, Shared: q.Get("level") == jobs.LevelShared, Search: q.Get("q"), Favorites: q.Get("favorite") == "true",
		Source: q.Get("source"), Category: q.Get("category"),
	})
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[*jobs.Script]{Items: items})
	return nil
}

// scriptCategories lists the categories a script can have, in the order the
// console offers them: the built-in library's (ADR-0094), which an
// installation's own scripts may carry too.
func (a *API) scriptCategories(w http.ResponseWriter, _ *http.Request) error {
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[string]{Items: scriptlib.Categories})
	return nil
}

func (a *API) createScript(w http.ResponseWriter, r *http.Request) error {
	var in jobs.ScriptInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	sc, err := a.svc.CreateScript(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, sc)
	return nil
}

func (a *API) getScript(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	sc, err := a.svc.GetScript(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, sc)
	return nil
}

func (a *API) updateScript(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in jobs.ScriptPatch
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	sc, err := a.svc.UpdateScript(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, sc)
	return nil
}

func (a *API) favoriteScript(w http.ResponseWriter, r *http.Request) error {
	return a.setFavorite(w, r, true)
}

func (a *API) unfavoriteScript(w http.ResponseWriter, r *http.Request) error {
	return a.setFavorite(w, r, false)
}

func (a *API) setFavorite(w http.ResponseWriter, r *http.Request, favorite bool) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	sc, err := a.svc.SetScriptFavorite(r.Context(), httpapi.Caller(r), id, favorite)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, sc)
	return nil
}

func (a *API) deleteScript(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteScript(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) listJobs(w http.ResponseWriter, r *http.Request) error {
	device, err := httpapi.QueryID(r, "deviceId")
	if err != nil {
		return err
	}
	script, err := httpapi.QueryID(r, "scriptId")
	if err != nil {
		return err
	}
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
	items, err := a.svc.ListJobs(r.Context(), httpapi.Caller(r), jobs.JobQuery{
		OrganizationID: org, SiteID: site, GroupID: group, DeviceID: device, ScriptID: script, Status: r.URL.Query().Get("status"),
		Kind: r.URL.Query().Get("kind"),
	})
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[*jobs.Job]{Items: items})
	return nil
}

func (a *API) createJob(w http.ResponseWriter, r *http.Request) error {
	var in jobs.JobInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	j, err := a.svc.CreateJob(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, j)
	return nil
}

// createSoftwareJob installs, updates or removes a package (ADR-0028).
func (a *API) createSoftwareJob(w http.ResponseWriter, r *http.Request) error {
	var in jobs.SoftwareInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	j, err := a.svc.CreateSoftwareJob(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, j)
	return nil
}

// checkOfficeDevices says, per computer, whether an Office job would be
// accepted (ADR-0105). It creates nothing.
func (a *API) checkOfficeDevices(w http.ResponseWriter, r *http.Request) error {
	var in jobs.SoftwareInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	vs, err := a.svc.CheckOfficeDevices(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"devices": vs})
	return nil
}

func (a *API) createHardeningJob(w http.ResponseWriter, r *http.Request) error {
	var in jobs.HardeningInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	j, err := a.svc.CreateHardeningJob(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, j)
	return nil
}

// runWinmod starts one action of a Windows management module (ADR-0073).
func (a *API) runWinmod(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	in := jobs.WinmodInput{DeviceID: id, Action: r.PathValue("action")}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	run, err := a.svc.RunWinmod(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	if len(run.Generated) > 0 {
		// A password the server made is shown once, never cached.
		w.Header().Set("Cache-Control", "no-store")
	}
	httpapi.WriteJSON(w, http.StatusAccepted, run)
	return nil
}

// winmodResult returns a winmod run's typed result.
func (a *API) winmodResult(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	res, err := a.svc.ReadWinmodResult(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, res)
	return nil
}

func (a *API) deviceHardening(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	h, err := a.svc.DeviceHardening(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, h)
	return nil
}

// deviceScriptRuns lists a device's script runs, newest first, a page at a
// time, for the Scripts page. Output is read run by run, never here.
func (a *API) deviceScriptRuns(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	limit, err := httpapi.QueryCount(r, "limit", jobs.DefaultDeviceRunsPage, 1, jobs.MaxDeviceRunsPage)
	if err != nil {
		return err
	}
	page, err := a.svc.ListDeviceScriptRuns(r.Context(), httpapi.Caller(r), id, r.URL.Query().Get("cursor"), limit)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[*jobs.DeviceRun]{Items: page.Items, Next: page.NextCursor})
	return nil
}

func (a *API) getJob(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	j, err := a.svc.GetJob(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, j)
	return nil
}

// jobArguments returns a job's argument values, each read audited
// (ADR-0063).
func (a *API) jobArguments(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	args, err := a.svc.ReadArguments(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, args)
	return nil
}

func (a *API) cancelJob(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	j, err := a.svc.CancelJob(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, j)
	return nil
}

func (a *API) listRuns(w http.ResponseWriter, r *http.Request) error {
	device, err := httpapi.QueryID(r, "deviceId")
	if err != nil {
		return err
	}
	group, err := httpapi.QueryID(r, "groupId")
	if err != nil {
		return err
	}
	items, err := a.svc.ListRuns(r.Context(), httpapi.Caller(r), jobs.RunQuery{DeviceID: device, GroupID: group, Kind: r.URL.Query().Get("kind")})
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[*jobs.Run]{Items: items})
	return nil
}

func (a *API) getRun(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	run, err := a.svc.GetRun(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, run)
	return nil
}

// runOutput returns what a run printed, each read audited (ADR-0063), or,
// with ?download=stdout, stderr or json, a file of it (ADR-0064).
// runLiveOutput answers the tail of a running script's output, for the page
// to poll while the run is open.
func (a *API) runLiveOutput(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.ReadLiveOutput(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) runOutput(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if q := r.URL.Query(); q.Has("download") {
		// A file of output leaves the console, so it needs a fresh second
		// factor; reading it on the page does not (ADR-0063).
		if err := a.outputStepUp(r); err != nil {
			return err
		}
		f, err := a.svc.DownloadOutput(r.Context(), httpapi.Caller(r), id, q.Get("download"))
		if err != nil {
			return err
		}
		contentType := "text/plain; charset=utf-8"
		if q.Get("download") == jobs.DownloadJSON {
			contentType = "application/json; charset=utf-8"
		}
		writeFile(w, f, contentType)
		return nil
	}
	out, err := a.svc.ReadOutput(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

// outputStepUp asks a browser session for a fresh second factor before a file
// of output (ADR-0063). An API key has no session to step up, so it is not
// asked: the service still requires job.view_sensitive of the key's owner at
// the run's site, and records the read.
func (a *API) outputStepUp(r *http.Request) error {
	if id := httpapi.IdentityFrom(r.Context()); id != nil && id.APIKey {
		return nil
	}
	return a.sessions.StepUp(r)
}

// writeFile sends a download. Its name is letters, digits, '.', '_', '-'
// (jobs.fileName) and its body what a script printed, never rendered: an
// attachment, of a text or JSON type, under nosniff and the console's CSP.
func writeFile(w http.ResponseWriter, f *jobs.File, contentType string) {
	h := w.Header()
	h.Set("Content-Type", contentType)
	h.Set("Content-Disposition", `attachment; filename="`+f.Name+`"`)
	h.Set("Content-Length", strconv.Itoa(len(f.Body)))
	h.Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(f.Body) //nolint:gosec // an attachment of a text, CSV or JSON type, sent with nosniff: never rendered as a page
}

// jobOutputZip sends a job's output as a ZIP archive. Every run's read is
// recorded, and committed, before the first byte is sent (ADR-0064). Each
// person may ask for six at once, then one every 10 seconds (zipBurst,
// zipEvery); a request beyond that is answered 429 before anything is read
// or recorded.
func (a *API) jobOutputZip(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.outputStepUp(r); err != nil {
		return err
	}
	c := httpapi.Caller(r)
	if !a.zips.Allow(c.Actor.ID.String()) {
		return errTooManyZips
	}
	arc, err := a.svc.OutputArchive(r.Context(), c, id)
	if err != nil {
		return err
	}
	h := w.Header()
	h.Set("Content-Type", "application/zip")
	h.Set("Content-Disposition", `attachment; filename="`+arc.Name+`"`)
	h.Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	if err := arc.Write(r.Context(), w); err != nil {
		// The answer has begun: break it off, so the client sees a failed
		// download rather than a short archive.
		httpapi.LoggerFrom(r.Context()).Warn("sending a job's output archive failed", "error", err, "job_id", id)
		panic(http.ErrAbortHandler)
	}
	return nil
}

// jobResultsCSV sends a job's results without output, recorded as an
// export (ADR-0064).
func (a *API) jobResultsCSV(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	f, err := a.svc.ResultsCSV(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	writeFile(w, f, "text/csv; charset=utf-8")
	return nil
}

// removeRunOutput empties a finished run's output at once and returns the
// run.
func (a *API) removeRunOutput(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	run, err := a.svc.RemoveOutput(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, run)
	return nil
}

func (a *API) cancelRun(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	run, err := a.svc.CancelRun(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, run)
	return nil
}

// hardeningGuards lists a device's connectivity guards (ADR-0054, W3).
func (a *API) hardeningGuards(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.DeviceGuards(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[jobs.HardeningGuard]{Items: items})
	return nil
}

// keepHardeningGuard asks for an armed guard's change to stand now.
func (a *API) keepHardeningGuard(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	g, err := a.svc.KeepGuard(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, g)
	return nil
}

// windowsCatalog lists Windows' hardening modules and their settings.
func (a *API) windowsCatalog(w http.ResponseWriter, _ *http.Request) error {
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[jobs.WindowsCatalogModule]{Items: jobs.WindowsCatalog()})
	return nil
}

// windowsFleet sums up the Windows computers of an organization, site or group.
func (a *API) windowsFleet(w http.ResponseWriter, r *http.Request) error {
	var sc jobs.FleetScope
	var err error
	if sc.OrganizationID, err = httpapi.QueryID(r, "organizationId"); err != nil {
		return err
	}
	if sc.SiteID, err = httpapi.QueryID(r, "siteId"); err != nil {
		return err
	}
	if sc.GroupID, err = httpapi.QueryID(r, "groupId"); err != nil {
		return err
	}
	f, err := a.svc.HardeningFleet(r.Context(), httpapi.Caller(r), sc)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, f)
	return nil
}

// registryQuery starts one read of a Windows device's registry (ADR-0067).
func (a *API) registryQuery(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	in := jobs.RegistryQueryInput{DeviceID: id}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	run, err := a.svc.CreateRegistryQuery(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, run)
	return nil
}

// registryChange starts one change of a Windows device's registry (ADR-0067,
// slice 2). A protected key needs step-up and the device's name typed.
func (a *API) registryChange(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	in := jobs.RegistryChangeInput{DeviceID: id}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	run, err := a.svc.CreateRegistryChange(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, run)
	return nil
}

// registryImportPreview says what a .reg file would do, without touching the device.
func (a *API) registryImportPreview(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	in := jobs.RegistryImportInput{DeviceID: id}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	p, err := a.svc.PreviewRegistryImport(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, p)
	return nil
}

// registryImport imports a .reg file as one change.
func (a *API) registryImport(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	in := jobs.RegistryImportInput{DeviceID: id}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	run, err := a.svc.CreateRegistryImport(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, run)
	return nil
}

// registryUndo puts back what a finished change did, from its backup.
func (a *API) registryUndo(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Anyway      bool   `json:"anyway"`
		ConfirmName string `json:"confirmName"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	run, err := a.svc.CreateRegistryUndo(r.Context(), httpapi.Caller(r), id, in.Anyway, in.ConfirmName)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, run)
	return nil
}

// previewTargets counts what an organization, site or device group resolves
// to for a script or a registry change, before the job is made (ADR-0064).
func (a *API) previewTargets(w http.ResponseWriter, r *http.Request) error {
	var in jobs.PreviewIn
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	counts, err := a.svc.PreviewTargets(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, counts)
	return nil
}

// registryBulkChange makes one change on several devices (ADR-0067, slice 4).
func (a *API) registryBulkChange(w http.ResponseWriter, r *http.Request) error {
	var in jobs.RegistryBulkInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	run, err := a.svc.CreateRegistryBulkChange(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, run)
	return nil
}

// registryUndoAll undoes a bulk change on every device it can.
func (a *API) registryUndoAll(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Anyway       bool `json:"anyway"`
		ConfirmCount int  `json:"confirmCount"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	res, err := a.svc.UndoRegistryBulkChange(r.Context(), httpapi.Caller(r), id, in.ConfirmCount, in.Anyway)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, res)
	return nil
}

// registryReveal shows one masked value kept apart, to a holder of
// registry.view whose session stepped up; recorded as registry.reveal.
func (a *API) registryReveal(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	v, err := a.svc.RevealMasked(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, v)
	return nil
}

// registryRemoveData removes a registry change's data (its input, results and
// masked values), by someone other than its author.
func (a *API) registryRemoveData(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.RemoveRegistryChangeData(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

// registryChanges lists a device's registry changes.
func (a *API) registryChanges(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	rows, err := a.svc.ListRegistryChanges(r.Context(), httpapi.Caller(r), id, 100)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, rows)
	return nil
}

// runResult returns a structured run's result (ADR-0067): never cached, as
// it may hold registry data.
func (a *API) runResult(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	res, err := a.svc.ReadRegistryResult(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, res)
	return nil
}

// registryExport downloads an export read as a .reg or JSON file.
func (a *API) registryExport(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	f, err := a.svc.ExportRegistry(r.Context(), httpapi.Caller(r), id, r.URL.Query().Get("format"))
	if err != nil {
		return err
	}
	h := w.Header()
	h.Set("Content-Type", f.ContentType)
	h.Set("Content-Disposition", `attachment; filename="`+f.Filename+`"`)
	h.Set("Content-Length", strconv.Itoa(len(f.Data)))
	h.Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(f.Data) //nolint:gosec // an attachment of a text or JSON type, sent with nosniff: never rendered as a page
	return nil
}

// eventlogQuery starts one operation of the event viewer on a Windows device
// (ADR-0068): channels, a query or its next page, an event, or a provider.
func (a *API) eventlogQuery(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	in := jobs.EventlogRequest{DeviceID: id}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	run, err := a.svc.CreateEventlogQuery(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, run)
	return nil
}

// eventlogManage starts one change of a Windows device's event log (ADR-0068,
// slices 4 and 6): its size, retention or on/off setting, an undo, or a clear.
// The service asks for the step-up.
func (a *API) eventlogManage(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	in := jobs.EventlogManageRequest{DeviceID: id}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	run, err := a.svc.CreateEventlogManage(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, run)
	return nil
}

// eventlogResult returns an event log run's result: never cached, as it holds
// events.
func (a *API) eventlogResult(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	res, err := a.svc.ReadEventlogResult(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, res)
	return nil
}
