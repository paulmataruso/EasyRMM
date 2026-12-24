// Package trmmimportapi exposes the TacticalRMM import (ADR-0123): Connect,
// Choose, Preview, Import, Move computers and Progress. Every route is for
// super administrators; Connect and Move computers need step-up sign-in.
//
// TRMM's API key comes in the X-TRMM-Key header of each request that talks
// to TRMM and is used for that request only (a move run keeps it in memory
// for at most two hours). It is never in a URL, a body, a log line, an audit
// record or an answer.
package trmmimportapi

import (
	"context"
	"net/http"
	"strconv"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/trmmimport"
)

// KeyHeader carries TRMM's API key from the browser.
const KeyHeader = "X-TRMM-Key"

// Service is what the routes call (trmmimport.Service).
type Service interface {
	Connect(ctx context.Context, c access.Caller, in trmmimport.ConnectInput, key string) (*trmmimport.Connected, error)
	ListImports(ctx context.Context, c access.Caller) ([]*trmmimport.Import, error)
	GetProgress(ctx context.Context, c access.Caller, id uuid.UUID) (*trmmimport.Progress, error)
	Visible(ctx context.Context, c access.Caller, id uuid.UUID, key string) (*trmmimport.Visible, error)
	SiteComputers(ctx context.Context, c access.Caller, id uuid.UUID, siteID int64, key string) ([]trmmimport.SiteComputer, error)
	ChooseSites(ctx context.Context, c access.Caller, id uuid.UUID, in trmmimport.SiteChoice, key string) (*trmmimport.Import, error)
	Preview(ctx context.Context, c access.Caller, id uuid.UUID, in trmmimport.PlanInput, key string) (*trmmimport.Plan, error)
	Import(ctx context.Context, c access.Caller, id uuid.UUID, in trmmimport.PlanInput, key string) (*trmmimport.Plan, error)
	MoveConfirmation(ctx context.Context, c access.Caller, id uuid.UUID, ids []uuid.UUID) (*trmmimport.Confirmation, error)
	StartMove(ctx context.Context, c access.Caller, id uuid.UUID, in trmmimport.MoveInput, key string) (*trmmimport.Run, error)
	GetRun(ctx context.Context, c access.Caller, id, runID uuid.UUID) (*trmmimport.Run, error)
	StopMove(ctx context.Context, c access.Caller, id, runID uuid.UUID) (*trmmimport.Run, error)
	ConfirmLink(ctx context.Context, c access.Caller, id, computerID, deviceID uuid.UUID) (*trmmimport.ProgressComputer, error)
	RefreshPatchPolicies(ctx context.Context, c access.Caller, id uuid.UUID, key string) (*trmmimport.Progress, error)
}

// StepUp is the session's step-up check (ADR-0055); httpapi.Sessions has it.
type StepUp interface{ StepUp(*http.Request) error }

// API serves the routes.
type API struct {
	svc    Service
	stepUp StepUp
}

// New builds the API.
func New(svc Service, s StepUp) *API { return &API{svc: svc, stepUp: s} }

// Register mounts the routes.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, stepUp bool, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(func(w http.ResponseWriter, r *http.Request) error {
			id := httpapi.IdentityFrom(r.Context())
			if id == nil || !id.Principal.IsSuperAdmin() {
				return apperr.ErrForbidden
			}
			if stepUp {
				if err := a.stepUp.StepUp(r); err != nil {
					return err
				}
			}
			return h(w, r)
		})))
	}
	const base = "/api/v1/trmm-imports"
	r("POST "+base+"/connect", true, a.connect)
	r("GET "+base, false, a.list)
	r("GET "+base+"/{id}", false, a.progress)
	r("GET "+base+"/{id}/visible", false, a.visible)
	r("GET "+base+"/{id}/sites/{siteId}/computers", false, a.siteComputers)
	r("PUT "+base+"/{id}/sites", false, a.sites)
	r("POST "+base+"/{id}/preview", false, a.preview)
	r("POST "+base+"/{id}/import", false, a.importNow)
	r("POST "+base+"/{id}/moves/confirmation", false, a.confirmation)
	r("POST "+base+"/{id}/moves", true, a.move)
	r("GET "+base+"/{id}/moves/{runId}", false, a.run)
	r("POST "+base+"/{id}/moves/{runId}/stop", false, a.stop)
	r("POST "+base+"/{id}/computers/{computerId}/link", false, a.link)
	r("POST "+base+"/{id}/patch-policies", false, a.patchPolicies)
}

// key is the request's TRMM key; the service checks it.
func key(r *http.Request) string { return r.Header.Get(KeyHeader) }

func (a *API) connect(w http.ResponseWriter, r *http.Request) error {
	var in trmmimport.ConnectInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.Connect(r.Context(), httpapi.Caller(r), in, key(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, out)
	return nil
}

func (a *API) list(w http.ResponseWriter, r *http.Request) error {
	out, err := a.svc.ListImports(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"items": out})
	return nil
}

func (a *API) progress(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.GetProgress(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) visible(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.Visible(r.Context(), httpapi.Caller(r), id, key(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) siteComputers(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	site, err := strconv.ParseInt(r.PathValue("siteId"), 10, 64)
	if err != nil {
		return apperr.Invalid("siteId", "That is not a TacticalRMM site ID.")
	}
	out, err := a.svc.SiteComputers(r.Context(), httpapi.Caller(r), id, site, key(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"computers": out})
	return nil
}

func (a *API) sites(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in trmmimport.SiteChoice
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.ChooseSites(r.Context(), httpapi.Caller(r), id, in, key(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) plan(w http.ResponseWriter, r *http.Request, apply bool) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in trmmimport.PlanInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	f := a.svc.Preview
	if apply {
		f = a.svc.Import
	}
	out, err := f(r.Context(), httpapi.Caller(r), id, in, key(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) preview(w http.ResponseWriter, r *http.Request) error   { return a.plan(w, r, false) }
func (a *API) importNow(w http.ResponseWriter, r *http.Request) error { return a.plan(w, r, true) }

func (a *API) confirmation(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		ComputerIDs []uuid.UUID `json:"computerIds"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.MoveConfirmation(r.Context(), httpapi.Caller(r), id, in.ComputerIDs)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) move(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in trmmimport.MoveInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.StartMove(r.Context(), httpapi.Caller(r), id, in, key(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, out)
	return nil
}

func ids(r *http.Request, second string) (uuid.UUID, uuid.UUID, error) {
	id, err := httpapi.PathID(r)
	if err != nil {
		return uuid.Nil, uuid.Nil, err
	}
	other, err := httpapi.PathUUID(r, second)
	return id, other, err
}

func (a *API) run(w http.ResponseWriter, r *http.Request) error {
	id, runID, err := ids(r, "runId")
	if err != nil {
		return err
	}
	out, err := a.svc.GetRun(r.Context(), httpapi.Caller(r), id, runID)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) stop(w http.ResponseWriter, r *http.Request) error {
	id, runID, err := ids(r, "runId")
	if err != nil {
		return err
	}
	out, err := a.svc.StopMove(r.Context(), httpapi.Caller(r), id, runID)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) link(w http.ResponseWriter, r *http.Request) error {
	id, computerID, err := ids(r, "computerId")
	if err != nil {
		return err
	}
	var in struct {
		DeviceID uuid.UUID `json:"deviceId"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if in.DeviceID == uuid.Nil {
		return apperr.Invalid("deviceId", "Choose the device.")
	}
	out, err := a.svc.ConfirmLink(r.Context(), httpapi.Caller(r), id, computerID, in.DeviceID)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) patchPolicies(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.RefreshPatchPolicies(r.Context(), httpapi.Caller(r), id, key(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}
