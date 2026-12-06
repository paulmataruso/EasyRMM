// Package changesapi exposes a computer's revertible changes to the console:
// the open change and the last closed ones, keeping a change, and putting it
// back now.
package changesapi

import (
	"context"
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
)

// API serves the routes.
type API struct {
	svc      *changes.Service
	sessions *httpapi.Sessions
}

// New builds the API.
func New(svc *changes.Service, sessions *httpapi.Sessions) *API {
	return &API{svc: svc, sessions: sessions}
}

// Register mounts the routes. Keeping is a tier 1 action: the person's sign-in is what the change put at risk.
// Reverting now asks for a second factor, like the changes themselves.
func (a *API) Register(mux *http.ServeMux) {
	const dev = "/api/v1/devices/{id}/changes"
	mux.Handle("GET "+dev, httpapi.RequireActive(httpapi.Handle(a.list)))
	mux.Handle("POST "+dev+"/{opId}/keep", httpapi.RequireActive(httpapi.Handle(a.keep)))
	mux.Handle("POST "+dev+"/{opId}/revert", httpapi.RequireActive(a.sessions.RequireStepUp(httpapi.Handle(a.revert))))
}

func (a *API) list(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	list, err := a.svc.List(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"changes": list})
	return nil
}

// answer is the change as it is now and the job that was sent (none when the change had ended).
type answer struct {
	Change *changes.Change `json:"change"`
	Job    *jobs.Job       `json:"job"`
}

func (a *API) keep(w http.ResponseWriter, r *http.Request) error {
	return a.send(w, r, a.svc.Keep)
}

func (a *API) revert(w http.ResponseWriter, r *http.Request) error {
	return a.send(w, r, a.svc.Revert)
}

func (a *API) send(w http.ResponseWriter, r *http.Request, do func(ctx context.Context, c access.Caller, device, opID uuid.UUID) (*changes.Change, *jobs.Job, error)) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	op, err := httpapi.PathUUID(r, "opId")
	if err != nil {
		return err
	}
	ch, job, err := do(r.Context(), httpapi.Caller(r), id, op)
	if err != nil {
		return err
	}
	status := http.StatusAccepted
	if job == nil {
		status = http.StatusOK
	}
	httpapi.WriteJSON(w, status, answer{Change: ch, Job: job})
	return nil
}
