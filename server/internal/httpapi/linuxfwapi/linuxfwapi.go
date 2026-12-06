// Package linuxfwapi exposes the Linux firewall module to the console
// (ADR-0090).
package linuxfwapi

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/linuxfw"
)

// API serves the firewall routes.
type API struct {
	svc      *linuxfw.Service
	sessions *httpapi.Sessions
}

// New builds the API.
func New(svc *linuxfw.Service, sessions *httpapi.Sessions) *API {
	return &API{svc: svc, sessions: sessions}
}

// Register mounts the routes. Every route requires a fully signed-in
// session. Reads answer with what the last job found; everything that
// reaches the computer starts a job and answers 202 with it.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	const dev = "/api/v1/devices/{id}/firewall/linux"
	r("GET "+dev+"/status", a.status)
	r("GET "+dev+"/rules", a.rules)
	r("POST "+dev+"/refresh", a.refresh)
	r("POST "+dev+"/rules", a.addRule)
	// Changing or removing a rule asks for a second factor and the computer's name, like removing the rules of a template.
	mux.Handle("DELETE "+dev+"/rules/{ruleId}", httpapi.RequireActive(a.sessions.RequireStepUp(httpapi.Handle(a.removeRule))))
	mux.Handle("PUT "+dev+"/rules/{ruleId}", httpapi.RequireActive(a.sessions.RequireStepUp(httpapi.Handle(a.replaceRule))))
	r("PUT "+dev+"/template", a.assign)
	r("POST "+dev+"/template/apply", a.applyTemplate)
	r("POST "+dev+"/template/preview", a.previewTemplate)
	// Removing rules asks for a second factor, like the other changes that can lock a computer out.
	mux.Handle("POST "+dev+"/template/prune", httpapi.RequireActive(a.sessions.RequireStepUp(httpapi.Handle(a.pruneTemplate))))
	r("POST "+dev+"/template/keep", a.keepTemplate)
	r("POST "+dev+"/drift-check", a.driftCheck)
	r("GET /api/v1/firewall/linux/templates", a.listTemplates)
	r("POST /api/v1/firewall/linux/templates", a.createTemplate)
}

func (a *API) status(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	st, err := a.svc.Status(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, st)
	return nil
}

func (a *API) rules(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	rules, err := a.svc.ListRules(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, rules)
	return nil
}

// refreshInput asks for the computer to be read again: its firewall
// (status) or its firewall and rules (rules, the default).
type refreshInput struct {
	Action string `json:"action"`
}

func (a *API) refresh(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in refreshInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if in.Action == "" {
		in.Action = linuxfw.ActionRules
	}
	if in.Action != linuxfw.ActionRules && in.Action != linuxfw.ActionStatus {
		return apperr.Invalid("action", "Choose status or rules.")
	}
	return a.start(w, r, id, linuxfw.Params{Action: in.Action})
}

func (a *API) addRule(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var rule linuxfw.Rule
	if err := httpapi.DecodeJSON(w, r, &rule); err != nil {
		return err
	}
	return a.start(w, r, id, linuxfw.Params{Action: linuxfw.ActionRuleAdd, Rule: &rule})
}

// replaceInput is the new rule and, optionally, the operation ID the console made when its dialog opened (a
// change of a rule EasyRMM did not add is armed under it).
type replaceInput struct {
	Confirm string       `json:"confirm"`
	OpID    uuid.UUID    `json:"opId"`
	Rule    linuxfw.Rule `json:"rule"`
}

// replaceRule changes a rule that is there: the new rule goes in the old one's place.
func (a *API) replaceRule(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in replaceInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	j, err := a.svc.Replace(r.Context(), httpapi.Caller(r), id, r.PathValue("ruleId"), in.Confirm, in.OpID, in.Rule)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, j)
	return nil
}

func (a *API) removeRule(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	// A removal of a rule EasyRMM did not add is a change that goes back by itself; its operation ID may come with it.
	var op uuid.UUID
	if q := r.URL.Query().Get("opId"); q != "" {
		if op, err = uuid.Parse(q); err != nil {
			return apperr.Invalid("opId", "The operation ID is not valid.")
		}
	}
	j, err := a.svc.Remove(r.Context(), httpapi.Caller(r), id, r.PathValue("ruleId"), r.URL.Query().Get("confirm"), op)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, j)
	return nil
}

type assignInput struct {
	TemplateID *uuid.UUID `json:"templateId"`
}

func (a *API) assign(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in assignInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	st, err := a.svc.AssignTemplate(r.Context(), httpapi.Caller(r), id, in.TemplateID)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, st)
	return nil
}

func (a *API) applyTemplate(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	return a.start(w, r, id, linuxfw.Params{Action: linuxfw.ActionTemplateApply, Mode: linuxfw.ModeApply})
}

// previewTemplate lists the rules a removal would take away, and which must stay. It changes nothing.
func (a *API) previewTemplate(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	return a.start(w, r, id, linuxfw.Params{Action: linuxfw.ActionTemplateApply, Mode: linuxfw.ModePreview})
}

// keepTemplate cancels the revert of a removal and makes it permanent.
func (a *API) keepTemplate(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	return a.start(w, r, id, linuxfw.Params{Action: linuxfw.ActionTemplateApply, Mode: linuxfw.ModeKeep})
}

type pruneInput struct {
	Confirm string   `json:"confirm"`
	Keys    []string `json:"keys"`
}

// pruneTemplate removes the previewed rules that may go, after a step-up and the computer's name; they come back
// by themselves unless the change is kept.
func (a *API) pruneTemplate(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in pruneInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	j, err := a.svc.Prune(r.Context(), httpapi.Caller(r), id, in.Confirm, in.Keys)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, j)
	return nil
}

func (a *API) driftCheck(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	return a.start(w, r, id, linuxfw.Params{Action: linuxfw.ActionTemplateApply, Mode: linuxfw.ModeCheck})
}

func (a *API) start(w http.ResponseWriter, r *http.Request, device uuid.UUID, p linuxfw.Params) error {
	j, err := a.svc.Start(r.Context(), httpapi.Caller(r), device, p)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, j)
	return nil
}

func (a *API) listTemplates(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.QueryID(r, "organizationId")
	if err != nil {
		return err
	}
	list, err := a.svc.ListTemplates(r.Context(), httpapi.Caller(r), org)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"items": list})
	return nil
}

func (a *API) createTemplate(w http.ResponseWriter, r *http.Request) error {
	var in linuxfw.TemplateInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	t, err := a.svc.CreateTemplate(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, t)
	return nil
}
