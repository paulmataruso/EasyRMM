package gpoapi

import (
	"net/http"
	"strconv"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/grouppolicy"
)

// The administrative-template routes (ADR-0083 section 3): the copy of the controller's PolicyDefinitions and what is built from
// it. Running a listing, a fetch or a change is the winmod routes' job; these read what the server keeps.
func (a *API) registerAdmx(r func(string, httpapi.HandlerFunc)) {
	r("GET /api/v1/devices/{id}/gpo/admx/status", a.admxStatus)
	r("GET /api/v1/devices/{id}/gpo/admx/tree", a.admxTree)
	r("GET /api/v1/devices/{id}/gpo/admx/policies", a.admxPolicies)
	r("GET /api/v1/devices/{id}/gpo/admx/policy", a.admxPolicy)
	r("GET /api/v1/devices/{id}/gpo/admx/extra", a.admxExtra)
	r("POST /api/v1/devices/{id}/gpo/admx/plan", a.admxPlan)
	r("GET /api/v1/devices/{id}/gpo/diff", a.diff)
}

func reply(w http.ResponseWriter, v any, err error) error {
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, v)
	return nil
}

func (a *API) admxStatus(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	v, err := a.svc.AdmxStatus(r.Context(), httpapi.Caller(r), id)
	return reply(w, v, err)
}

func (a *API) admxTree(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	v, err := a.svc.AdmxTree(r.Context(), httpapi.Caller(r), id)
	return reply(w, v, err)
}

func atoi(r *http.Request, name string, def int) int {
	if n, err := strconv.Atoi(r.URL.Query().Get(name)); err == nil {
		return n
	}
	return def
}

func (a *API) admxPolicies(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	q := r.URL.Query()
	class := q.Get("class")
	if class != "" && class != "Machine" && class != "User" {
		return apperr.Invalid("class", "Use Machine or User.")
	}
	if len(q.Get("q")) > 200 {
		return apperr.Invalid("q", "That search is too long.")
	}
	v, err := a.svc.AdmxPolicies(r.Context(), httpapi.Caller(r), id, q.Get("q"), q.Get("category"), class, q.Get("gpoId"), q.Get("scope"),
		q.Get("configured") == "1", atoi(r, "offset", 0), atoi(r, "limit", 50))
	return reply(w, v, err)
}

func (a *API) admxPolicy(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	q := r.URL.Query()
	v, err := a.svc.AdmxPolicy(r.Context(), httpapi.Caller(r), id, q.Get("id"), q.Get("gpoId"))
	return reply(w, v, err)
}

func (a *API) admxExtra(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	q := r.URL.Query()
	if _, err := uuid.Parse(q.Get("gpoId")); err != nil && q.Get("gpoId") != grouppolicy.LocalGPO {
		return apperr.Invalid("gpoId", "This is not a GPO identifier.")
	}
	v, err := a.svc.AdmxExtra(r.Context(), httpapi.Caller(r), id, q.Get("gpoId"), q.Get("scope"))
	return reply(w, v, err)
}

func (a *API) admxPlan(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in grouppolicy.PlanRequest
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	v, err := a.svc.PlanChange(r.Context(), httpapi.Caller(r), id, in)
	return reply(w, v, err)
}

func (a *API) diff(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	q := r.URL.Query()
	gpo := q.Get("gpoId")
	if _, err := uuid.Parse(gpo); err != nil {
		return apperr.Invalid("gpoId", "This is not a GPO identifier.")
	}
	parse := func(name string) (*uuid.UUID, error) {
		if q.Get(name) == "" {
			return nil, nil
		}
		u, err := uuid.Parse(q.Get(name))
		if err != nil {
			return nil, apperr.Invalid(name, "This is not a backup identifier.")
		}
		return &u, nil
	}
	b, err := parse("backupId")
	if err != nil {
		return err
	}
	o, err := parse("otherId")
	if err != nil {
		return err
	}
	v, err := a.svc.Diff(r.Context(), httpapi.Caller(r), id, gpo, b, o)
	return reply(w, v, err)
}
