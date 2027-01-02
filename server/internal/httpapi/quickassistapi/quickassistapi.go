// Package quickassistapi serves Quick Assist (ADR-0080): the console's
// routes for links and sessions, and the public page a user opens from a
// link. The page and its download are public by design; they answer one
// message for every link that cannot be used.
package quickassistapi

import (
	"bytes"
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"html/template"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	texttemplate "text/template"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/qaticket"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
)

// StepUp is what the API asks of the session (httpapi.Sessions).
type StepUp interface {
	StepUp(r *http.Request) error
}

// Builds is the agent builds the server serves (agents.Builds).
type Builds interface {
	ForRunner(goos, goarch string) (agents.Build, bool)
	Open(file string) (io.ReadSeekCloser, agents.Build, error)
}

// API serves the routes.
type API struct {
	svc    *quickassist.Service
	stepUp StepUp
	builds Builds
}

// New builds the API. builds may be nil: the page then offers no download.
func New(svc *quickassist.Service, stepUp StepUp, builds Builds) *API {
	return &API{svc: svc, stepUp: stepUp, builds: builds}
}

// Register mounts the routes.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/quickassist/settings", a.getSettings)
	r("PUT /api/v1/quickassist/settings", a.putSettings)
	r("PUT /api/v1/quickassist/settings/default-life", a.putDefaultLife)
	r("GET /api/v1/quickassist/branding", a.getBranding)
	r("PUT /api/v1/quickassist/branding", a.putBranding)
	r("DELETE /api/v1/quickassist/branding", a.resetBranding)
	r("GET /api/v1/quickassist/branding/logo", a.getLogo)
	r("POST /api/v1/quickassist/branding/logo", a.putLogo)
	r("DELETE /api/v1/quickassist/branding/logo", a.deleteLogo)
	r("GET /api/v1/quickassist/waiting", a.waiting)
	r("GET /api/v1/organizations/{id}/quickassist/links", a.listLinks)
	r("POST /api/v1/organizations/{id}/quickassist/links", a.createLink)
	r("POST /api/v1/quickassist/links/{id}/revoke", a.revokeLink)
	r("POST /api/v1/quickassist/links/{id}/pause", a.pauseLink)
	r("GET /api/v1/organizations/{id}/quickassist/sessions", a.listSessions)
	r("GET /api/v1/quickassist/requests", a.listRequests)
	r("GET /api/v1/organizations/{id}/quickassist/stream", a.stream)
	r("GET /api/v1/quickassist/sessions/{id}/direct", a.direct)
	r("GET /api/v1/organizations/{id}/quickassist/engine", a.getOrgEngine)
	r("PUT /api/v1/organizations/{id}/quickassist/engine", a.putOrgEngine)
	r("POST /api/v1/quickassist/sessions/{id}/accept", a.accept)
	r("POST /api/v1/quickassist/sessions/{id}/issue-code", a.issueCode)
	r("POST /api/v1/quickassist/sessions/{id}/decline", a.decline)
	r("POST /api/v1/quickassist/sessions/{id}/end", a.end)
	r("POST /api/v1/quickassist/sessions/{id}/takeover", a.takeover)
	r("POST /api/v1/quickassist/sessions/{id}/extend", a.extend)
	r("POST /api/v1/quickassist/sessions/{id}/ready-shown", a.readyShown)
	r("POST /api/v1/quickassist/sessions/{id}/install", a.install)
	r("GET /api/v1/support-portal/settings", a.getPortal)
	r("PUT /api/v1/support-portal/settings", a.putPortal)
	r("GET /api/v1/quickassist/session-options", a.getSessionOptions)
	r("PUT /api/v1/quickassist/session-options", a.putSessionOptions)

	// The Instant Support portal (ADR-0144): a standing public landing page and
	// its one-step "start" that hands out the same runner Quick Assist serves.
	mux.Handle("GET /support", httpapi.Handle(a.supportPage))
	mux.Handle("GET /support/logo", httpapi.Handle(a.supportLogo))
	mux.Handle("POST /support/start", httpapi.Handle(a.supportStart))

	mux.Handle("GET /qa/{token}", httpapi.Handle(a.page))
	mux.Handle("GET /qa/{token}/download", httpapi.Handle(a.download))
	mux.Handle("GET /qa/{token}/program", httpapi.Handle(a.program))
	mux.Handle("GET /qa/{token}/run.sh", httpapi.Handle(a.runScript))
	mux.Handle("POST "+qaticket.PathCode, httpapi.Handle(a.code))
}

type modeBody struct {
	Mode               string `json:"mode"`
	DefaultLifeMinutes int    `json:"defaultLifeMinutes,omitempty"`
	// The limits (ADR-0080): idle limit, session length, retention, bucket, caps.
	quickassist.Settings
	// EngineDefaults are the platform's default remote engine for each system (ADR-0095).
	EngineDefaults quickassist.EngineDefaults `json:"engineDefaults"`
}

// putBody is a change to the settings: the link mode (second factor), the limits, or both.
type putBody struct {
	Mode string `json:"mode"`
	quickassist.SettingsPatch
	EngineDefaults *quickassist.EngineDefaultsPatch `json:"engineDefaults"`
}

func (a *API) getSettings(w http.ResponseWriter, r *http.Request) error {
	m, err := a.svc.Mode(r.Context())
	if err != nil {
		return err
	}
	life, err := a.svc.DefaultLife(r.Context())
	if err != nil {
		return err
	}
	lim, err := a.svc.LoadSettings(r.Context())
	if err != nil {
		return err
	}
	ed, err := a.svc.EngineDefaults(r.Context())
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, modeBody{Mode: m, DefaultLifeMinutes: int(life / time.Minute), Settings: lim, EngineDefaults: ed})
	return nil
}

// putDefaultLife sets the default lifetime of a new one-time link, for the whole app.
func (a *API) putDefaultLife(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		Minutes int `json:"minutes"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.svc.SetDefaultLife(r.Context(), httpapi.Caller(r), in.Minutes); err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, in)
	return nil
}

func (a *API) putSettings(w http.ResponseWriter, r *http.Request) error {
	var in putBody
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if in.Mode != "" {
		// Lifting the restriction changes who may be sent an unsigned program.
		if err := a.stepUp.StepUp(r); err != nil {
			return err
		}
		if err := a.svc.SetMode(r.Context(), httpapi.Caller(r), in.Mode); err != nil {
			return err
		}
	}
	lim, err := a.svc.UpdateSettings(r.Context(), httpapi.Caller(r), in.SettingsPatch)
	if err != nil {
		return err
	}
	if in.EngineDefaults != nil {
		if _, err := a.svc.SetEngineDefaults(r.Context(), httpapi.Caller(r), *in.EngineDefaults); err != nil {
			return err
		}
	}
	ed, err := a.svc.EngineDefaults(r.Context())
	if err != nil {
		return err
	}
	m, err := a.svc.Mode(r.Context())
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, modeBody{Mode: m, Settings: lim, EngineDefaults: ed})
	return nil
}

func (a *API) waiting(w http.ResponseWriter, r *http.Request) error {
	n, err := a.svc.Waiting(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, map[string]int{"waiting": n})
	return nil
}

func (a *API) listLinks(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	l, err := a.svc.ListLinks(r.Context(), httpapi.Caller(r), org)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"links": l})
	return nil
}

type createBody struct {
	Kind          string     `json:"kind"`
	Name          string     `json:"name"`
	Note          string     `json:"note"`
	SiteID        *uuid.UUID `json:"siteId"`
	LifeMinutes   int        `json:"lifeMinutes"`
	Engine        string     `json:"engine"`
	ConsoleOrigin string     `json:"-"`
}

func (a *API) createLink(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in createBody
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	// A permanent link is a standing door to the request queue: step-up.
	if in.Kind == quickassist.KindPermanent {
		if err := a.stepUp.StepUp(r); err != nil {
			return err
		}
	}
	l, err := a.svc.CreateLink(r.Context(), httpapi.Caller(r), quickassist.CreateInput{
		OrganizationID: org, SiteID: in.SiteID, Kind: in.Kind, Name: in.Name, Note: in.Note,
		Life: time.Duration(in.LifeMinutes) * time.Minute, Engine: in.Engine,
	})
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusCreated, l)
	return nil
}

func (a *API) revokeLink(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	l, err := a.svc.RevokeLink(r.Context(), httpapi.Caller(r), id, func() error { return a.stepUp.StepUp(r) })
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, l)
	return nil
}

func (a *API) pauseLink(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Paused bool `json:"paused"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	l, err := a.svc.PauseLink(r.Context(), httpapi.Caller(r), id, in.Paused)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, l)
	return nil
}

func (a *API) listSessions(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	states := []string{quickassist.SessionRequested, quickassist.SessionActive}
	if q := r.URL.Query().Get("state"); q != "" {
		states = nil
		for _, s := range strings.Split(q, ",") {
			switch s {
			case "requested", "active", "declined", "ended", "lost":
				states = append(states, s)
			default:
				return httpapi.BadRequest("Unknown state " + strconv.Quote(s) + ".")
			}
		}
	}
	l, err := a.svc.ListSessions(r.Context(), httpapi.Caller(r), org, states)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"sessions": l})
	return nil
}

// listRequests lists the public-page (Instant Support) requests, which belong
// to no organization (ADR-0144). Anyone who may view Quick Assist sees them.
func (a *API) listRequests(w http.ResponseWriter, r *http.Request) error {
	states := []string{quickassist.SessionRequested, quickassist.SessionActive}
	if q := r.URL.Query().Get("state"); q != "" {
		states = nil
		for _, s := range strings.Split(q, ",") {
			switch s {
			case "requested", "active", "declined", "ended", "lost":
				states = append(states, s)
			default:
				return httpapi.BadRequest("Unknown state " + strconv.Quote(s) + ".")
			}
		}
	}
	l, err := a.svc.ListRequests(r.Context(), httpapi.Caller(r), states)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"sessions": l})
	return nil
}

func (a *API) accept(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Code string `json:"code"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.Accept(r.Context(), httpapi.Caller(r), id, in.Code)
	var wrong *quickassist.ErrWrongCode
	if errors.As(err, &wrong) {
		return &httpapi.Error{Status: http.StatusUnprocessableEntity, Code: "wrong_code",
			Message: "That is not the code on the user's screen. Tries left: " + strconv.Itoa(wrong.Left) + "."}
	}
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *API) simple(f func(r *http.Request, id uuid.UUID) error) httpapi.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) error {
		id, err := httpapi.PathID(r)
		if err != nil {
			return err
		}
		if err := f(r, id); err != nil {
			return err
		}
		w.WriteHeader(http.StatusNoContent)
		return nil
	}
}

// issueCode takes a tech-issued-code session (ADR-0145): the server mints the
// six-digit code, records this technician, and returns it once so the console
// can read it to the caller, who types it into the runner.
func (a *API) issueCode(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	x, code, err := a.svc.IssueCode(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, struct {
		*quickassist.Session
		Code string `json:"code"`
	}{Session: x, Code: code})
	return nil
}

func (a *API) getSessionOptions(w http.ResponseWriter, r *http.Request) error {
	o, err := a.svc.GetSessionOptions(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, o)
	return nil
}

func (a *API) putSessionOptions(w http.ResponseWriter, r *http.Request) error {
	var in quickassist.SessionOptionsPatch
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	o, err := a.svc.SetSessionOptions(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, o)
	return nil
}

func (a *API) decline(w http.ResponseWriter, r *http.Request) error {
	return a.simple(func(r *http.Request, id uuid.UUID) error { return a.svc.Decline(r.Context(), httpapi.Caller(r), id) })(w, r)
}

func (a *API) end(w http.ResponseWriter, r *http.Request) error {
	return a.simple(func(r *http.Request, id uuid.UUID) error { return a.svc.End(r.Context(), httpapi.Caller(r), id) })(w, r)
}

// readyShown records that the holder's console shows Connect (a step time).
func (a *API) readyShown(w http.ResponseWriter, r *http.Request) error {
	return a.simple(func(r *http.Request, id uuid.UUID) error {
		return a.svc.ConsoleReady(r.Context(), httpapi.Caller(r), id)
	})(w, r)
}

// install asks to keep the agent on the computer. It needs a second factor
// within five minutes; nothing happens until the user agrees on their screen.
func (a *API) install(w http.ResponseWriter, r *http.Request) error {
	if err := a.stepUp.StepUp(r); err != nil {
		return err
	}
	return a.simple(func(r *http.Request, id uuid.UUID) error {
		return a.svc.RequestInstall(r.Context(), httpapi.Caller(r), id)
	})(w, r)
}

// extend lengthens an active session once.
func (a *API) extend(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	x, err := a.svc.ExtendSession(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *API) takeover(w http.ResponseWriter, r *http.Request) error {
	return a.simple(func(r *http.Request, id uuid.UUID) error { return a.svc.Takeover(r.Context(), httpapi.Caller(r), id) })(w, r)
}

// The public page. One message for every link that cannot be used.
var pageTmpl = template.Must(template.New("qa").Parse(`<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="referrer" content="no-referrer"><title>Remote support</title>
<style>
*,*::before,*::after{box-sizing:border-box}
body{font:16px/1.6 system-ui,-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;
  margin:0;padding:0;color:#0f172a;background:#f4f6f9;min-height:100vh;display:flex;flex-direction:column;align-items:center;justify-content:center}
.wrap{width:100%;max-width:32rem;margin:2rem auto;padding:0 1rem}
.card{background:#fff;border-radius:12px;box-shadow:0 1px 3px rgba(15,23,42,.08),0 4px 12px rgba(15,23,42,.04);padding:2rem;border:1px solid #dde3ea}
.brand{display:flex;align-items:center;gap:.5rem;margin-bottom:1.5rem;padding-bottom:1rem;border-bottom:1px solid #dde3ea}
.brand svg{width:28px;height:28px;flex-shrink:0}
.brand span{font-size:.875rem;font-weight:600;color:#5b6678;letter-spacing:.02em;text-transform:uppercase}
h1{font-size:1.25rem;font-weight:600;color:#0f172a;margin:0 0 .25rem}
.org{color:#2563eb;font-weight:500}
.sub{color:#5b6678;font-size:.875rem;margin:0 0 1.25rem}
.info{font-size:.9rem;color:#3a4452;line-height:1.65;margin:0 0 1.25rem}
.note{background:#e7efff;color:#1e3a5f;padding:.75rem 1rem;border-radius:8px;font-size:.85rem;line-height:1.55;margin:0 0 1.5rem;border-left:3px solid #2563eb}
.note.warn{background:#fdf1df;color:#7c4a03;border-left-color:#b45309}
.note.test{background:#fde8e8;color:#8b1a1a;border-left-color:#c62828}
.btns{display:flex;gap:.75rem;flex-wrap:wrap}
.sums{margin-top:1rem;font-size:.8rem}.sums p code{word-break:break-all}.sum code{word-break:break-all;font-size:.75rem}
.btn{display:inline-flex;align-items:center;gap:.5rem;padding:.65rem 1.25rem;border-radius:8px;font-size:.9rem;font-weight:500;text-decoration:none;transition:background .15s,box-shadow .15s}
.btn-primary{background:#2563eb;color:#fff;border:none}
.btn-primary:hover{background:#1d4ed8;box-shadow:0 2px 8px rgba(37,99,235,.25)}
.btn-secondary{background:#fff;color:#0f172a;border:1px solid #c5ced9}
.btn-secondary:hover{background:#eef2f7;border-color:#9aa6b8}
.btn svg{width:18px;height:18px;fill:currentColor}
.server{font-weight:600;color:#0f172a}
.code{font:600 1.1rem/1.4 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;letter-spacing:.08em}
.cmd{display:block;margin-top:.4rem;padding:.5rem .75rem;border-radius:6px;background:#eef2f7;font:.8rem/1.5 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;word-break:break-all;user-select:all}
.expired{text-align:center;padding:3rem 1rem}
.expired h1{font-size:1.5rem;color:#5b6678;margin-bottom:.5rem}
.expired p{color:#8a94a6;font-size:.95rem}
@media(prefers-color-scheme:dark){
  body{background:#0b0f17;color:#e6ebf2}
  .card{background:#121824;border-color:#243044;box-shadow:0 1px 3px rgba(0,0,0,.2),0 4px 12px rgba(0,0,0,.15)}
  .brand{border-bottom-color:#243044}
  .brand span{color:#9aa6b8}
  h1{color:#e6ebf2}
  .org{color:#4f8cff}
  .sub{color:#9aa6b8}
  .info{color:#c0c9d6}
  .note{background:#15233d;color:#b8d4ff;border-left-color:#4f8cff}
  .note.warn{background:#2d2410;color:#fbbf24;border-left-color:#fbbf24}
  .note.test{background:#2f1517;color:#f87171;border-left-color:#f87171}
  .btn-primary{background:#4f8cff;color:#06101f}
  .btn-primary:hover{background:#6a9dff}
  .btn-secondary{background:#171e2c;color:#e6ebf2;border-color:#33415a}
  .btn-secondary:hover{background:#1c2433;border-color:#4a5568}
  .server{color:#e6ebf2}
  .cmd{background:#171e2c}
  .expired h1{color:#9aa6b8}
  .expired p{color:#6b778b}
}
</style></head><body>
<div class="wrap">
{{if .OK}}<div class="card">
  <div class="brand"><svg viewBox="0 0 24 24" fill="none" xmlns="http://www.w3.org/2000/svg"><rect x="2" y="3" width="20" height="14" rx="2" stroke="currentColor" stroke-width="1.5"/><path d="M8 21h8M12 17v4" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/><path d="M7 8h4M7 11h6" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" opacity=".5"/></svg><span>Remote Support</span></div>
  <h1>Support from <span class="org">{{.Organization}}</span></h1>
  {{if .Name}}<p class="sub">{{.Name}}</p>{{else}}<div style="margin-bottom:1rem"></div>{{end}}
  {{if .Test}}<p class="note test">This is a test link. The program is not yet signed.</p>{{end}}
  <p class="info">This downloads a small program that lets a technician see and control your screen, run programs, view your computer details and installed updates, and transfer files &mdash; until you close its window. It asks your permission first and shows a six-digit code to read to the technician. It installs nothing and removes itself when the session ends.</p>
  <p class="note warn">Your browser or Windows may warn that this program is unrecognized. Verify that the address shown in the program is <span class="server">{{.Server}}</span> and matches what your technician tells you. Only run it if you initiated this call.</p>
  {{if .Code}}<p class="note">Link code: <strong class="code">{{.Code}}</strong><br>If the program says it has no ticket, or you got it another way, type this code and the address <span class="server">{{.Server}}</span> when it asks. <a href="{{.Path}}/program?os=windows">Windows program without a ticket</a> &middot; <a href="{{.Path}}/program?os=linux">Linux</a></p>{{end}}
  <div class="btns">
    <a class="btn btn-primary" href="{{.Path}}/download?os=windows"><svg viewBox="0 0 24 24"><path d="M3 5.548l7.066-.966v6.825H3V5.548zm0 12.904l7.066.966v-6.825H3v5.859zm7.945 1.086L21 21V12.593H10.945v6.945zM10.945 4.462V11.407H21V3l-10.055 1.462z"/></svg>Windows</a>
    <a class="btn btn-secondary" href="{{.Path}}/download?os=linux"><svg viewBox="0 0 24 24"><path d="M12.504 2c-.404.008-.793.168-1.128.45-.568.48-.9 1.258-1.025 2.088a5.252 5.252 0 00-.047 1.26c-.395.326-.724.726-.977 1.166a5.14 5.14 0 00-.563 1.467c-.125.585-.16 1.173-.085 1.68-.49.422-.855.978-1.09 1.593-.234.613-.34 1.274-.32 1.943a4.44 4.44 0 00.335 1.624c-.386.46-.645 1.03-.778 1.63a4.724 4.724 0 00-.043 1.864c.09.616.3 1.198.615 1.683.316.488.743.878 1.244 1.117a3.1 3.1 0 001.555.287c.516-.024.998-.16 1.43-.38a3.9 3.9 0 001.11-.89c.42.233.886.388 1.367.455.48.067.976.044 1.448-.07.472-.113.912-.316 1.29-.594.267.3.57.564.907.776.337.21.705.37 1.09.47a3.1 3.1 0 001.556.025c.508-.125.964-.386 1.335-.748a3.4 3.4 0 00.838-1.372c.185-.54.253-1.117.198-1.695a4.5 4.5 0 00-.428-1.597 3.8 3.8 0 00.447-.965c.138-.49.17-1.007.096-1.52a3.74 3.74 0 00-.524-1.428 4.22 4.22 0 00-1.055-1.11 5.14 5.14 0 00.03-1.08 4.3 4.3 0 00-.316-1.26 4.1 4.1 0 00-.7-1.1 3.6 3.6 0 00-1.028-.82 5.4 5.4 0 00-.23-1.388 4.14 4.14 0 00-.627-1.195A2.63 2.63 0 0014.14 2.2a2.1 2.1 0 00-.637-.178A2.2 2.2 0 0012.504 2z"/></svg>Linux</a>
  </div>
  <p class="info">On Linux you can also run <code>curl -fsSL {{.Server}}{{.Path}}/run.sh | sh</code> in a terminal.</p>
  {{if .Programs}}<div class="sums"><p class="info">To check the download, compare its SHA-256 with the one for your computer. Your file is this program followed by a short ticket, so check only the first bytes as long as the size shown (for example <code>head -c SIZE file | sha256sum</code>). On Windows, in PowerShell: <code>$b = New-Object byte[] SIZE; $f = [IO.File]::OpenRead("file"); [void]$f.Read($b, 0, SIZE); $f.Close(); (Get-FileHash -InputStream ([IO.MemoryStream]$b)).Hash</code></p>
  {{range .Programs}}<p class="sum"><span>{{.Label}}</span> <code>{{.SHA256}}</code> <span>({{.Size}} bytes)</span></p>{{end}}</div>{{end}}
</div>
  <p class="info" style="margin-top:1.25rem">On Linux you can also run this in a terminal: <code class="cmd">curl -fsSL {{.Server}}{{.Path}}/run.sh | sh</code></p>
</div>
{{else}}<div class="card expired">
  <svg viewBox="0 0 24 24" fill="none" xmlns="http://www.w3.org/2000/svg" style="width:48px;height:48px;margin:0 auto 1rem;display:block;color:#8a94a6"><circle cx="12" cy="12" r="9" stroke="currentColor" stroke-width="1.5"/><path d="M12 7v5l3 3" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/></svg>
  <h1>This link has expired</h1>
  <p>Please contact your technician for a new link.</p>
</div>{{end}}
</div>
</body></html>`))

type pageData struct {
	OK                               bool
	Organization, Name, Server, Path string
	Test                             bool
	Code                             string
	// Programs are the runners this server can hand out, each with the
	// SHA-256 of the program the user downloads.
	Programs []program
}

type program struct {
	Label, SHA256 string
	Size          int64
}

func secureHeaders(w http.ResponseWriter) {
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
	h.Set("Content-Type", "text/html; charset=utf-8")
}

func (a *API) page(w http.ResponseWriter, r *http.Request) error {
	secureHeaders(w)
	tok := r.PathValue("token")
	p, err := a.svc.Resolve(r.Context(), httpapi.ClientIP(r), tok)
	switch {
	case errors.Is(err, quickassist.ErrRateLimited):
		return &httpapi.Error{Status: http.StatusTooManyRequests, Code: "rate_limited", Message: "Too many requests. Try again later."}
	case errors.Is(err, quickassist.ErrLinkUnavailable):
		w.WriteHeader(http.StatusNotFound)
		return pageTmpl.Execute(w, pageData{})
	case err != nil:
		return err
	}
	return pageTmpl.Execute(w, pageData{OK: true, Organization: p.Organization, Name: p.Name, Server: p.Server, Test: p.Test, Path: "/qa/" + tok, Code: p.Code, Programs: a.programs()})
}

// programs lists the runners the server has, with their SHA-256, for the page.
func (a *API) programs() []program {
	if a.builds == nil {
		return nil
	}
	var out []program
	for _, os := range []string{"windows", "linux"} {
		for _, arch := range []string{"amd64", "arm64"} {
			if b, ok := a.builds.ForRunner(os, arch); ok && b.SHA256 != "" {
				out = append(out, program{Label: osLabel[os] + " " + arch, SHA256: b.SHA256, Size: b.Size})
			}
		}
	}
	return out
}

var osLabel = map[string]string{"windows": "Windows", "linux": "Linux"}

func (a *API) download(w http.ResponseWriter, r *http.Request) error {
	if a.builds == nil {
		return httpapi.ErrNotFound
	}
	goos, b, err := a.build(r)
	if err != nil {
		return err
	}
	trailer, _, err := a.svc.Download(r.Context(), httpapi.ClientIP(r), r.PathValue("token"))
	if done, err := refuse(w, err); done {
		return err
	}
	return a.serveProgram(w, goos, b, trailer)
}

// program serves the program without a ticket, for the user who types the
// link code instead (a signed program cannot carry a ticket). It does not use
// the link up: the code does that.
func (a *API) program(w http.ResponseWriter, r *http.Request) error {
	if a.builds == nil {
		return httpapi.ErrNotFound
	}
	goos, b, err := a.build(r)
	if err != nil {
		return err
	}
	_, err = a.svc.Resolve(r.Context(), httpapi.ClientIP(r), r.PathValue("token"))
	if done, err := refuse(w, err); done {
		return err
	}
	return a.serveProgram(w, goos, b, nil)
}

// code trades a link code for the ticket a download would carry (ADR-0080).
func (a *API) code(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		Code string `json:"code"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	trailer, err := a.svc.RedeemCode(r.Context(), httpapi.ClientIP(r), in.Code)
	switch {
	case errors.Is(err, quickassist.ErrRateLimited), errors.Is(err, quickassist.ErrThrottled):
		w.Header().Set("Retry-After", "180")
		return &httpapi.Error{Status: http.StatusTooManyRequests, Code: "rate_limited", Message: "Too many tries. Wait a few minutes."}
	case errors.Is(err, quickassist.ErrLinkUnavailable):
		return &httpapi.Error{Status: http.StatusNotFound, Code: "link_unavailable", Message: "That code is not valid, or its link has ended. Ask your technician for a new link."}
	case err != nil:
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"ticket": trailer})
	return nil
}

// build reads the platform a request asks for and finds the program's build.
func (a *API) build(r *http.Request) (string, agents.Build, error) {
	goos := r.URL.Query().Get("os")
	if goos != "windows" && goos != "linux" {
		return "", agents.Build{}, httpapi.BadRequest("Choose windows or linux.")
	}
	goarch := r.URL.Query().Get("arch")
	if goarch == "" {
		goarch = "amd64"
	}
	if goarch != "amd64" && goarch != "arm64" {
		return "", agents.Build{}, httpapi.BadRequest("Choose amd64 or arm64.")
	}
	b, ok := a.builds.ForRunner(goos, goarch)
	if !ok {
		return "", agents.Build{}, httpapi.ErrNotFound
	}
	return goos, b, nil
}

// refuse answers a link that cannot be used with the one page every such link
// gets. It reports whether it answered (or the error is to be returned).
func refuse(w http.ResponseWriter, err error) (bool, error) {
	switch {
	case errors.Is(err, quickassist.ErrRateLimited), errors.Is(err, quickassist.ErrThrottled):
		secureHeaders(w)
		w.Header().Set("Retry-After", "180")
		w.WriteHeader(http.StatusTooManyRequests)
		return true, pageTmpl.Execute(w, pageData{})
	case errors.Is(err, quickassist.ErrLinkUnavailable):
		secureHeaders(w)
		w.WriteHeader(http.StatusNotFound)
		return true, pageTmpl.Execute(w, pageData{})
	case err != nil:
		return true, err
	}
	return false, nil
}

// serveProgram sends the runner, with the ticket's trailer when there is one.
func (a *API) serveProgram(w http.ResponseWriter, goos string, b agents.Build, trailer []byte) error {
	f, _, err := a.builds.Open(b.File)
	if err != nil {
		return httpapi.ErrNotFound
	}
	defer func() { _ = f.Close() }()
	name := "easyrmm-quick-assist"
	if goos == "windows" {
		name += ".exe"
	}
	h := w.Header()
	h.Set("Content-Type", "application/octet-stream")
	h.Set("Content-Disposition", `attachment; filename="`+name+`"`)
	h.Set("Content-Length", strconv.FormatInt(b.Size+int64(len(trailer)), 10))
	h.Set("Cache-Control", "no-store")
	h.Set("X-Program-Sha256", b.SHA256)
	if _, err := io.Copy(w, f); err != nil {
		return nil
	}
	_, _ = w.Write(trailer)
	return nil
}

// getPortal and putPortal are the console's settings for the Instant Support
// portal (ADR-0144). Both need the platform-wide settings permission, checked
// in the service.
func (a *API) getPortal(w http.ResponseWriter, r *http.Request) error {
	p, err := a.svc.GetPortal(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, p)
	return nil
}

func (a *API) putPortal(w http.ResponseWriter, r *http.Request) error {
	var in quickassist.PortalPatch
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	p, err := a.svc.SetPortal(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, p)
	return nil
}

// The Instant Support landing page. It shows the shared Quick Assist brand, the
// administrator's headline and message, a short who-are-you form, and one button
// per system that downloads the same run-once program. Its CSP allows the logo
// (img-src 'self') and the form's own POST (form-action 'self'); nothing else.
var supportTmpl = template.Must(template.New("support").Parse(`<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="referrer" content="no-referrer"><title>Get remote support</title>
<style>
*,*::before,*::after{box-sizing:border-box}
body{font:16px/1.6 system-ui,-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;
  margin:0;padding:0;color:#0f172a;background:#f4f6f9;min-height:100vh;display:flex;flex-direction:column;align-items:center;justify-content:center}
.wrap{width:100%;max-width:32rem;margin:2rem auto;padding:0 1rem}
.card{background:#fff;border-radius:12px;box-shadow:0 1px 3px rgba(15,23,42,.08),0 4px 12px rgba(15,23,42,.04);padding:2rem;border:1px solid #dde3ea}
.brand{display:flex;align-items:center;gap:.6rem;margin-bottom:1.5rem;padding-bottom:1rem;border-bottom:1px solid #dde3ea}
.brand svg{width:28px;height:28px;flex-shrink:0;color:#2563eb}
.brand img{max-height:32px;max-width:160px;display:block}
.brand span{font-size:.9rem;font-weight:600;color:#3a4452}
h1{font-size:1.3rem;font-weight:600;color:#0f172a;margin:0 0 .35rem}
.sub{color:#5b6678;font-size:.95rem;margin:0 0 1.25rem;white-space:pre-line}
.info{font-size:.9rem;color:#3a4452;line-height:1.65;margin:0 0 1.25rem}
.note{background:#e7efff;color:#1e3a5f;padding:.75rem 1rem;border-radius:8px;font-size:.85rem;line-height:1.55;margin:0 0 1.25rem;border-left:3px solid #2563eb}
.note.warn{background:#fdf1df;color:#7c4a03;border-left-color:#b45309}
label{display:block;margin:0 0 .85rem;font-size:.85rem;font-weight:500;color:#3a4452}
input,textarea{width:100%;margin-top:.3rem;padding:.6rem .75rem;border:1px solid #c5ced9;border-radius:8px;font:inherit;font-size:.9rem;background:#fff;color:#0f172a}
input:focus,textarea:focus{outline:2px solid #2563eb;outline-offset:1px;border-color:#2563eb}
textarea{resize:vertical;min-height:4.5rem}
fieldset{border:none;margin:0;padding:0}
legend{font-size:.8rem;font-weight:600;color:#5b6678;text-transform:uppercase;letter-spacing:.03em;margin-bottom:.85rem;padding:0}
.btns{display:flex;gap:.75rem;flex-wrap:wrap;margin-top:.25rem}
.btn{display:inline-flex;align-items:center;gap:.5rem;padding:.65rem 1.25rem;border-radius:8px;font:inherit;font-size:.9rem;font-weight:500;cursor:pointer;transition:background .15s,box-shadow .15s}
.btn svg{width:18px;height:18px;fill:currentColor}
.btn-primary{background:#2563eb;color:#fff;border:1px solid #2563eb}
.btn-primary:hover{background:#1d4ed8;box-shadow:0 2px 8px rgba(37,99,235,.25)}
.btn-secondary{background:#fff;color:#0f172a;border:1px solid #c5ced9}
.btn-secondary:hover{background:#eef2f7;border-color:#9aa6b8}
.server{font-weight:600}
.expired{text-align:center;padding:3rem 1rem}
.expired h1{font-size:1.5rem;color:#5b6678;margin-bottom:.5rem}
.expired p{color:#8a94a6;font-size:.95rem}
@media(prefers-color-scheme:dark){
  body{background:#0b0f17;color:#e6ebf2}
  .card{background:#121824;border-color:#243044;box-shadow:0 1px 3px rgba(0,0,0,.2),0 4px 12px rgba(0,0,0,.15)}
  .brand{border-bottom-color:#243044}.brand svg{color:#4f8cff}.brand span{color:#c0c9d6}
  h1{color:#e6ebf2}.sub{color:#9aa6b8}.info{color:#c0c9d6}
  .note{background:#15233d;color:#b8d4ff;border-left-color:#4f8cff}
  .note.warn{background:#2d2410;color:#fbbf24;border-left-color:#fbbf24}
  label{color:#c0c9d6}legend{color:#9aa6b8}
  input,textarea{background:#171e2c;color:#e6ebf2;border-color:#33415a}
  .btn-primary{background:#4f8cff;color:#06101f;border-color:#4f8cff}
  .btn-primary:hover{background:#6a9dff}
  .btn-secondary{background:#171e2c;color:#e6ebf2;border-color:#33415a}
  .btn-secondary:hover{background:#1c2433;border-color:#4a5568}
  .expired h1{color:#9aa6b8}.expired p{color:#6b778b}
}
</style></head><body>
<div class="wrap">
{{if .OK}}<div class="card">
  <div class="brand">
    {{if .HasLogo}}<img src="/support/logo" alt="{{.Brand}}">{{else}}<svg viewBox="62 62 388 388" xmlns="http://www.w3.org/2000/svg" role="img" aria-label="EasyRMM"><defs><linearGradient id="aqua" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#35f2ed"/><stop offset="1" stop-color="#00a9d6"/></linearGradient><linearGradient id="green" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#b4ff43"/><stop offset="1" stop-color="#00c985"/></linearGradient></defs><circle cx="256" cy="256" r="185" fill="#102b39" stroke="#1c5667" stroke-width="18"/><rect x="146" y="150" width="220" height="148" rx="18" fill="#0c2230" stroke="url(#aqua)" stroke-width="22"/><path d="M170 232 H212 L234 190 L262 276 L286 214 L302 232 H342" fill="none" stroke="url(#green)" stroke-width="16" stroke-linecap="round" stroke-linejoin="round"/><path d="M238 306 h36 v30 h-36z" fill="url(#aqua)"/><rect x="190" y="334" width="132" height="22" rx="11" fill="url(#aqua)"/></svg><span>{{.Brand}}</span>{{end}}
  </div>
  <h1>{{.Headline}}</h1>
  {{if .Message}}<p class="sub">{{.Message}}</p>{{end}}
  <p class="note warn">Only continue if you contacted {{.Brand}} for support. {{.Brand}} will never call you out of the blue and ask you to start a session here.</p>
  <form method="POST" action="/support/start">
    <fieldset>
      <legend>Tell us who you are</legend>
      <label>First name<input name="first" maxlength="120" autocomplete="given-name" required></label>
      <label>Last name<input name="last" maxlength="120" autocomplete="family-name" required></label>
    </fieldset>
    <p class="info">Choose your system. A small program downloads; run it, click <strong>Allow</strong>, and read the six-digit code it shows to your technician. It installs nothing and removes itself when the session ends.</p>
    <div class="btns">
      <button class="btn btn-primary" name="os" value="windows" type="submit"><svg viewBox="0 0 24 24"><path d="M3 5.548l7.066-.966v6.825H3V5.548zm0 12.904l7.066.966v-6.825H3v5.859zm7.945 1.086L21 21V12.593H10.945v6.945zM10.945 4.462V11.407H21V3l-10.055 1.462z"/></svg>Windows</button>
      <button class="btn btn-secondary" name="os" value="linux" type="submit"><svg viewBox="0 0 24 24"><path d="M12.504 2c-.404.008-.793.168-1.128.45-.568.48-.9 1.258-1.025 2.088a5.252 5.252 0 00-.047 1.26c-.395.326-.724.726-.977 1.166a5.14 5.14 0 00-.563 1.467c-.125.585-.16 1.173-.085 1.68-.49.422-.855.978-1.09 1.593-.234.613-.34 1.274-.32 1.943a4.44 4.44 0 00.335 1.624c-.386.46-.645 1.03-.778 1.63a4.724 4.724 0 00-.043 1.864c.09.616.3 1.198.615 1.683.316.488.743.878 1.244 1.117a3.1 3.1 0 001.555.287c.516-.024.998-.16 1.43-.38a3.9 3.9 0 001.11-.89c.42.233.886.388 1.367.455.48.067.976.044 1.448-.07.472-.113.912-.316 1.29-.594.267.3.57.564.907.776.337.21.705.37 1.09.47a3.1 3.1 0 001.556.025c.508-.125.964-.386 1.335-.748a3.4 3.4 0 00.838-1.372c.185-.54.253-1.117.198-1.695a4.5 4.5 0 00-.428-1.597 3.8 3.8 0 00.447-.965c.138-.49.17-1.007.096-1.52a3.74 3.74 0 00-.524-1.428 4.22 4.22 0 00-1.055-1.11 5.14 5.14 0 00.03-1.08 4.3 4.3 0 00-.316-1.26 4.1 4.1 0 00-.7-1.1 3.6 3.6 0 00-1.028-.82 5.4 5.4 0 00-.23-1.388 4.14 4.14 0 00-.627-1.195A2.63 2.63 0 0014.14 2.2a2.1 2.1 0 00-.637-.178A2.2 2.2 0 0012.504 2z"/></svg>Linux</button>
    </div>
  </form>
</div>
{{else}}<div class="card expired">
  <svg viewBox="0 0 24 24" fill="none" xmlns="http://www.w3.org/2000/svg" style="width:48px;height:48px;margin:0 auto 1rem;display:block;color:#8a94a6"><circle cx="12" cy="12" r="9" stroke="currentColor" stroke-width="1.5"/><path d="M12 8v4M12 16h.01" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"/></svg>
  <h1>Support is not available here</h1>
  <p>Please contact your technician for another way to connect.</p>
</div>{{end}}
</div>
</body></html>`))

type supportData struct {
	OK              bool
	Brand, Headline string
	Message         string
	HasLogo         bool
}

func portalHeaders(w http.ResponseWriter) {
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; img-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
	h.Set("Content-Type", "text/html; charset=utf-8")
}

func (a *API) supportPage(w http.ResponseWriter, r *http.Request) error {
	portalHeaders(w)
	pp, err := a.svc.PublicPortal(r.Context())
	if err != nil {
		return err
	}
	if !pp.Enabled {
		w.WriteHeader(http.StatusNotFound)
		return supportTmpl.Execute(w, supportData{})
	}
	brand := pp.BrandTitle
	if brand == "" {
		brand = "EasyRMM"
	}
	headline := pp.Headline
	if headline == "" {
		headline = "Start a remote support session"
	}
	return supportTmpl.Execute(w, supportData{
		OK: true, Brand: brand, HasLogo: pp.HasLogo, Headline: headline, Message: pp.Message,
	})
}

// supportLogo serves the shared Quick Assist branding logo for the landing
// page's <img>. It is the same logo runners are handed; no permission is needed.
func (a *API) supportLogo(w http.ResponseWriter, r *http.Request) error {
	logo, err := a.svc.PortalLogo(r.Context())
	if err != nil {
		return err
	}
	h := w.Header()
	h.Set("Content-Type", "image/png")
	h.Set("Content-Security-Policy", "default-src 'none'")
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("Cache-Control", "no-store")
	_, _ = w.Write(logo)
	return nil
}

// supportStart mints a one-time link carrying the caller's identity and hands
// back the runner with its ticket, in one step. The session and the
// technician's notice only appear when the runner enrolls after the user
// consents, so a download the user never runs leaves nothing behind.
func (a *API) supportStart(w http.ResponseWriter, r *http.Request) error {
	if a.builds == nil {
		return httpapi.ErrNotFound
	}
	if err := r.ParseForm(); err != nil {
		return httpapi.BadRequest("Could not read the form.")
	}
	goos := r.PostFormValue("os")
	if goos != "windows" && goos != "linux" {
		goos = "windows"
	}
	b, ok := a.builds.ForRunner(goos, "amd64")
	if !ok {
		return httpapi.ErrNotFound
	}
	trailer, err := a.svc.StartPortalSession(r.Context(), httpapi.ClientIP(r), quickassist.PortalIntake{
		First: r.PostFormValue("first"),
		Last:  r.PostFormValue("last"),
	})
	switch {
	case errors.Is(err, quickassist.ErrRateLimited), errors.Is(err, quickassist.ErrThrottled):
		w.Header().Set("Retry-After", "180")
		return &httpapi.Error{Status: http.StatusTooManyRequests, Code: "rate_limited", Message: "Too many requests. Try again in a few minutes."}
	case errors.Is(err, quickassist.ErrLinkUnavailable):
		return &httpapi.Error{Status: http.StatusNotFound, Code: "unavailable", Message: "Support is not available here right now."}
	case err != nil:
		return err
	}
	return a.serveProgram(w, goos, b, trailer)
}

// streamLife is how long one console stream lasts. The console opens another,
// and that one is checked against the session and the permission again.
const streamLife = 10 * time.Minute

// stream is the console's push channel for one organization's sessions
// (ADR-0059, ADR-0080): a WebSocket that says "a session changed" the moment
// it does, so the console asks again at once instead of on its next timer.
// The messages carry no session data; the console reads that through the
// ordinary, permission-checked list.
func (a *API) stream(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	events, cancel, err := a.svc.Watch(r.Context(), httpapi.Caller(r), org)
	if err != nil {
		return err
	}
	defer cancel()
	ws, err := websocket.Accept(w, r, nil) // the same origin only
	if err != nil {
		return nil // Accept has answered
	}
	defer func() { _ = ws.CloseNow() }()
	ctx, stop := context.WithTimeout(ws.CloseRead(r.Context()), streamLife)
	defer stop()
	for {
		select {
		case <-ctx.Done():
			_ = ws.Close(websocket.StatusNormalClosure, "renew")
			return nil
		case ev := <-events:
			b, _ := json.Marshal(ev)
			wc, wcancel := context.WithTimeout(ctx, 10*time.Second)
			err := ws.Write(wc, websocket.MessageText, b)
			wcancel()
			if err != nil {
				return nil
			}
		}
	}
}

//go:embed run.sh.tmpl
var runTemplate string

var runScriptTmpl = texttemplate.Must(texttemplate.New("run.sh").Parse(runTemplate))

// safeInScript allows what an address or a pin is made of, so it can sit in
// single quotes in the script.
var safeInScript = regexp.MustCompile(`^[A-Za-z0-9:/.\-_=+%\[\]]+$`)

// runScript serves the shell script a Linux user pipes to sh (ADR-0080,
// QA7): it fetches the runner for this link, runs it and deletes it. The link
// is checked here, but not used up: the script's download does that. A link
// that cannot be used answers 404, so curl -f fails and nothing reaches sh.
func (a *API) runScript(w http.ResponseWriter, r *http.Request) error {
	tok := r.PathValue("token")
	p, err := a.svc.Resolve(r.Context(), httpapi.ClientIP(r), tok)
	switch {
	case errors.Is(err, quickassist.ErrRateLimited):
		w.Header().Set("Retry-After", "180")
		return &httpapi.Error{Status: http.StatusTooManyRequests, Code: "rate_limited", Message: "Too many requests. Try again later."}
	case errors.Is(err, quickassist.ErrLinkUnavailable):
		return httpapi.ErrNotFound
	case err != nil:
		return err
	}
	server, pin := strings.TrimSuffix(p.Server, "/"), ""
	if o, ok := httpapi.OriginOf(r); ok && o.Console != "" {
		server, pin = strings.TrimSuffix(o.Console, "/"), o.Pin
	}
	if !safeInScript.MatchString(server) || (pin != "" && !safeInScript.MatchString(pin)) || !safeInScript.MatchString(tok) {
		return httpapi.ErrNotFound
	}
	var b bytes.Buffer
	if err := runScriptTmpl.Execute(&b, struct {
		Server, Base, Pin string
		HTTPS             bool
	}{server, server + "/qa/" + tok, pin, strings.HasPrefix(server, "https://")}); err != nil {
		return err
	}
	h := w.Header()
	h.Set("Content-Type", "text/x-shellscript; charset=utf-8")
	h.Set("Cache-Control", "no-store")
	h.Set("Referrer-Policy", "no-referrer")
	_, _ = w.Write(b.Bytes())
	return nil
}

// direct is the console's WebSocket for a Direct session's picture and input
// (ADR-0095). The session, the permission and the holder rule are checked by
// the service; the browser's same-origin rule by the upgrade.
func (a *API) direct(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	return a.svc.ViewerStream(w, r, httpapi.Caller(r), id)
}

// getOrgEngine says which remote engine the organization uses by default ("" is the platform's default).
func (a *API) getOrgEngine(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	e, err := a.svc.OrgEngine(r.Context(), httpapi.Caller(r), org)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]string{"engine": e})
	return nil
}

func (a *API) putOrgEngine(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Engine string `json:"engine"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.svc.SetOrgEngine(r.Context(), httpapi.Caller(r), org, in.Engine); err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]string{"engine": in.Engine})
	return nil
}

// getBranding is the splash's branding (ADR-0080), for Settings.
func (a *API) getBranding(w http.ResponseWriter, r *http.Request) error {
	b, err := a.svc.GetBranding(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, b)
	return nil
}

// putBranding changes the title and the message.
func (a *API) putBranding(w http.ResponseWriter, r *http.Request) error {
	var in quickassist.BrandingPatch
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	b, err := a.svc.SetBranding(r.Context(), httpapi.Caller(r), in, nil, false)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, b)
	return nil
}

// resetBranding puts the default splash back.
func (a *API) resetBranding(w http.ResponseWriter, r *http.Request) error {
	b, err := a.svc.SetBranding(r.Context(), httpapi.Caller(r), quickassist.BrandingPatch{}, nil, true)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, b)
	return nil
}

// putLogo takes the picture as the request's body (a PNG or JPEG file) and
// keeps it as a PNG of the server's own making.
func (a *API) putLogo(w http.ResponseWriter, r *http.Request) error {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, quickassist.MaxLogoUpload+1))
	if err != nil || len(body) > quickassist.MaxLogoUpload {
		return &httpapi.Error{Status: http.StatusRequestEntityTooLarge, Code: "too_large", Message: "The file is larger than 2 MB."}
	}
	if len(body) == 0 { // an empty upload is a mistake, not a removal (DELETE removes)
		_, _, err := quickassist.ProcessLogo(body)
		return err
	}
	b, err := a.svc.SetBranding(r.Context(), httpapi.Caller(r), quickassist.BrandingPatch{}, &body, false)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, b)
	return nil
}

func (a *API) deleteLogo(w http.ResponseWriter, r *http.Request) error {
	none := []byte{}
	b, err := a.svc.SetBranding(r.Context(), httpapi.Caller(r), quickassist.BrandingPatch{}, &none, false)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, b)
	return nil
}

// getLogo serves the stored logo to the preview.
func (a *API) getLogo(w http.ResponseWriter, r *http.Request) error {
	png, err := a.svc.BrandingLogo(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	h := w.Header()
	h.Set("Content-Type", "image/png")
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("Content-Security-Policy", "default-src 'none'; sandbox")
	h.Set("Cache-Control", "no-store")
	_, _ = w.Write(png)
	return nil
}
