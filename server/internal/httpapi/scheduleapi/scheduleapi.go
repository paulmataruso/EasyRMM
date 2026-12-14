// Package scheduleapi exposes scheduled tasks to the console (feature 11).
// Saving a task (create, edit, resume) needs a stepped-up session.
package scheduleapi

import (
	"context"
	"net/http"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/notify"
	"github.com/paulmataruso/easyrmm/server/internal/schedule"
)

// StepUp is what the API asks of the session: nil when it was stepped up
// within the window (httpapi.Sessions).
type StepUp interface {
	StepUp(r *http.Request) error
}

// Windows lists the maintenance windows' occurrences for the calendar (notify.Service).
type Windows interface {
	WindowCalendar(ctx context.Context, c access.Caller, org, site *uuid.UUID, from, to time.Time) ([]notify.WindowSpan, error)
}

// API serves the scheduled-task routes.
type API struct {
	svc     *schedule.Service
	stepUp  StepUp
	windows Windows
}

// New builds the API.
func New(svc *schedule.Service, stepUp StepUp, windows Windows) *API {
	return &API{svc: svc, stepUp: stepUp, windows: windows}
}

// Register mounts the routes. Every route requires a fully signed-in session.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	saved := func(h httpapi.HandlerFunc) httpapi.HandlerFunc {
		return func(w http.ResponseWriter, req *http.Request) error {
			if err := a.stepUp.StepUp(req); err != nil {
				return err
			}
			return h(w, req)
		}
	}
	r("GET /api/v1/scheduled-tasks", a.list)
	r("POST /api/v1/scheduled-tasks", saved(a.create))
	r("GET /api/v1/scheduled-tasks/upcoming", a.upcoming)
	r("GET /api/v1/scheduled-tasks/{id}", a.get)
	r("PATCH /api/v1/scheduled-tasks/{id}", saved(a.update))
	r("GET /api/v1/scheduled-tasks/calendar", a.calendar)
	r("GET /api/v1/scheduled-tasks/{id}/runs", a.history)
	r("GET /api/v1/scheduled-tasks/{id}/runs/{run}", a.run)
	r("POST /api/v1/scheduled-tasks/{id}/runs/{run}/retry", saved(a.retry))
	r("GET /api/v1/scheduled-tasks/{id}/preview", a.preview)
	r("POST /api/v1/scheduled-tasks/{id}/approve", saved(a.change(a.svc.Approve)))
	r("POST /api/v1/scheduled-tasks/{id}/pause", a.change(a.svc.Pause))
	r("POST /api/v1/scheduled-tasks/{id}/resume", saved(a.change(a.svc.Resume)))
	r("POST /api/v1/scheduled-tasks/{id}/cancel", a.change(a.svc.Cancel))
	r("DELETE /api/v1/scheduled-tasks/{id}", saved(a.remove))
}

func (a *API) list(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.QueryID(r, "organizationId")
	if err != nil {
		return err
	}
	site, err := httpapi.QueryID(r, "siteId")
	if err != nil {
		return err
	}
	items, err := a.svc.List(r.Context(), httpapi.Caller(r), schedule.Query{OrganizationID: org, SiteID: site, State: r.URL.Query().Get("state")})
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[*schedule.Task]{Items: items})
	return nil
}

func (a *API) upcoming(w http.ResponseWriter, r *http.Request) error {
	n, err := httpapi.QueryCount(r, "limit", 50, 1, 200)
	if err != nil {
		return err
	}
	items, err := a.svc.Upcoming(r.Context(), httpapi.Caller(r), n)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[*schedule.Task]{Items: items})
	return nil
}

func (a *API) create(w http.ResponseWriter, r *http.Request) error {
	var in schedule.Input
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	t, err := a.svc.Create(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, t)
	return nil
}

func (a *API) get(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	t, err := a.svc.Get(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, t)
	return nil
}

func (a *API) update(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var p schedule.Patch
	if err := httpapi.DecodeJSON(w, r, &p); err != nil {
		return err
	}
	t, err := a.svc.Update(r.Context(), httpapi.Caller(r), id, p)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, t)
	return nil
}

func (a *API) history(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	n, err := httpapi.QueryCount(r, "limit", 100, 1, 500)
	if err != nil {
		return err
	}
	items, err := a.svc.History(r.Context(), httpapi.Caller(r), id, n)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[*schedule.Run]{Items: items})
	return nil
}

// change serves pause, resume and cancel.
func (a *API) change(fn func(ctx context.Context, c access.Caller, id uuid.UUID) (*schedule.Task, error)) httpapi.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) error {
		id, err := httpapi.PathID(r)
		if err != nil {
			return err
		}
		t, err := fn(r.Context(), httpapi.Caller(r), id)
		if err != nil {
			return err
		}
		httpapi.WriteJSON(w, http.StatusOK, t)
		return nil
	}
}

func (a *API) run(w http.ResponseWriter, r *http.Request) error {
	id, run, err := ids(r)
	if err != nil {
		return err
	}
	out, err := a.svc.GetRun(r.Context(), httpapi.Caller(r), id, run)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) retry(w http.ResponseWriter, r *http.Request) error {
	id, run, err := ids(r)
	if err != nil {
		return err
	}
	var in struct {
		AcknowledgeScript string `json:"acknowledgeScript"`
	}
	if r.ContentLength != 0 {
		if err := httpapi.DecodeJSON(w, r, &in); err != nil {
			return err
		}
	}
	out, err := a.svc.Retry(r.Context(), httpapi.Caller(r), id, run, in.AcknowledgeScript)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, out)
	return nil
}

func (a *API) preview(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.DryRun(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

// ids reads the task and the run of a path.
func ids(r *http.Request) (task, run uuid.UUID, err error) {
	if task, err = httpapi.PathID(r); err != nil {
		return
	}
	run, err = uuid.Parse(r.PathValue("run"))
	if err != nil {
		err = apperr.NotFound()
	}
	return
}

// Calendar is the runs and the maintenance windows between two instants.
type Calendar struct {
	Entries []schedule.CalendarEntry `json:"entries"`
	Windows []notify.WindowSpan      `json:"windows"`
}

func (a *API) calendar(w http.ResponseWriter, r *http.Request) error {
	q := r.URL.Query()
	from, err1 := time.Parse(time.RFC3339, q.Get("from"))
	to, err2 := time.Parse(time.RFC3339, q.Get("to"))
	if err1 != nil || err2 != nil {
		return apperr.Invalid("from", "Give from and to as RFC 3339 times.")
	}
	org, err := httpapi.QueryID(r, "organizationId")
	if err != nil {
		return err
	}
	site, err := httpapi.QueryID(r, "siteId")
	if err != nil {
		return err
	}
	c := httpapi.Caller(r)
	entries, err := a.svc.Calendar(r.Context(), c, schedule.CalendarQuery{OrganizationID: org, SiteID: site, From: from, To: to})
	if err != nil {
		return err
	}
	var o, st *uuid.UUID
	if org != uuid.Nil {
		o = &org
	}
	if site != uuid.Nil {
		st = &site
	}
	windows, err := a.windows.WindowCalendar(r.Context(), c, o, st, from, to)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, Calendar{Entries: entries, Windows: windows})
	return nil
}

func (a *API) remove(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.Delete(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}
