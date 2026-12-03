package gpoapi

import (
	"net/http"
	"strconv"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/grouppolicy"
)

// The typed editors of the settings no cmdlet edits (ADR-0083 section 4): the model of an area of a GPO as last read, and the plan of a
// change, which the console then sends to the controller in pieces and runs as backup_edit.
func (a *API) registerEdit(r func(string, httpapi.HandlerFunc)) {
	r("GET /api/v1/devices/{id}/gpo/edit/model", a.editModel)
	r("POST /api/v1/devices/{id}/gpo/edit/plan", a.editPlan)
	r("GET /api/v1/devices/{id}/gpo/edit/plans/{planId}/chunks/{index}", a.editChunk)
}

func (a *API) editModel(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	q := r.URL.Query()
	v, err := a.svc.EditModel(r.Context(), httpapi.Caller(r), id, q.Get("gpoId"), q.Get("area"))
	return reply(w, v, err)
}

func (a *API) editPlan(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in grouppolicy.EditRequest
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	v, err := a.svc.PlanEdit(r.Context(), httpapi.Caller(r), id, in)
	return reply(w, v, err)
}

func (a *API) editChunk(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	plan, err := uuid.Parse(r.PathValue("planId"))
	if err != nil {
		return apperr.NotFound()
	}
	n, err := strconv.Atoi(r.PathValue("index"))
	if err != nil {
		return apperr.NotFound()
	}
	v, err := a.svc.EditChunk(r.Context(), httpapi.Caller(r), id, plan, n)
	return reply(w, v, err)
}
