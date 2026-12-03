// Package incidentapi exposes the replacements of the secrets that are not the
// job key after a leak (ADR-0057, "Amended 2026-12-03"): MeshCentral's keys,
// the patching engine's credentials and the certificate authority. Every
// route needs settings.manage everywhere (super administrators); every change
// also needs step-up authentication (ADR-0055). No response carries a secret.
package incidentapi

import (
	"context"
	"net/http"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/enginecreds"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/remote"
	"github.com/paulmataruso/easyrmm/server/internal/tlsauthority"
)

// RemoteKeys is the replacement of MeshCentral's keys (remote.Replacer).
type RemoteKeys interface {
	Status(ctx context.Context) (remote.RekeyStatus, error)
	Replace(ctx context.Context, by audit.Actor) error
	Rollback(ctx context.Context, by audit.Actor) error
	Finish(ctx context.Context, by audit.Actor) error
	Apply(ctx context.Context) error
}

// Authority is the replacement of EasyRMM's own certificate authority
// (tlsauthority.Service).
type Authority interface {
	Status(ctx context.Context) (tlsauthority.Status, error)
	Begin(ctx context.Context, by audit.Actor) (tlsauthority.Status, error)
	Resend(ctx context.Context) error
	Switch(ctx context.Context, by audit.Actor, strand bool) (tlsauthority.Status, error)
	Rollback(ctx context.Context, by audit.Actor) (tlsauthority.Status, error)
	Finish(ctx context.Context, by audit.Actor) (tlsauthority.Status, error)
	Remove(ctx context.Context, by audit.Actor) (tlsauthority.Status, error)
}

// Engine is the replacement of the patching engine's credentials through the
// host updater (enginecreds.Service).
type Engine interface {
	Status() (enginecreds.Status, error)
	Request(ctx context.Context, by audit.Actor, op string, statements, keyRing bool) (string, error)
}

// API serves the routes.
type API struct {
	sessions  *httpapi.Sessions
	remote    RemoteKeys
	authority Authority
	engine    Engine
}

// New builds the API; sessions asks for the step-up.
func New(sessions *httpapi.Sessions) *API { return &API{sessions: sessions} }

// WithRemoteKeys adds MeshCentral's keys. A nil replacer (remote access is
// off) adds nothing, and the routes answer 404.
func (a *API) WithRemoteKeys(r *remote.Replacer) *API {
	if r != nil {
		a.remote = r
	}
	return a
}

// WithAuthority adds the certificate authority's replacement. A nil service
// (the server does not use its own authority) adds nothing, and the routes
// answer 404.
func (a *API) WithAuthority(s *tlsauthority.Service) *API {
	if s != nil {
		a.authority = s
	}
	return a
}

// WithEngine adds the replacement of the patching engine's credentials.
func (a *API) WithEngine(e *enginecreds.Service) *API {
	if e != nil {
		a.engine = e
	}
	return a
}

// route mounts a super-administrator route, with the step-up for a change.
func (a *API) route(mux *http.ServeMux, pattern string, stepUp bool, h httpapi.HandlerFunc) {
	handler := httpapi.Handle(h)
	if stepUp {
		handler = a.sessions.RequireStepUp(handler)
	}
	mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(func(w http.ResponseWriter, r *http.Request) error {
		if !httpapi.Can(r, rbac.PermSettingsManage, rbac.Resource{}) {
			return apperr.Forbidden()
		}
		handler.ServeHTTP(w, r)
		return nil
	})))
}

// Register mounts the routes.
func (a *API) Register(mux *http.ServeMux) {
	a.route(mux, "GET /api/v1/settings/incident/remote-keys", false, a.remoteStatus)
	a.route(mux, "POST /api/v1/settings/incident/remote-keys/replace", true, a.remoteDo(func(ctx context.Context, by audit.Actor) error { return a.remote.Replace(ctx, by) }))
	a.route(mux, "POST /api/v1/settings/incident/remote-keys/rollback", true, a.remoteDo(func(ctx context.Context, by audit.Actor) error { return a.remote.Rollback(ctx, by) }))
	a.route(mux, "POST /api/v1/settings/incident/remote-keys/finish", true, a.remoteDo(func(ctx context.Context, by audit.Actor) error { return a.remote.Finish(ctx, by) }))
	a.route(mux, "POST /api/v1/settings/incident/remote-keys/apply", true, a.remoteDo(func(ctx context.Context, _ audit.Actor) error { return a.remote.Apply(ctx) }))
	const eng = "/api/v1/settings/incident/engine-credentials"
	a.route(mux, "GET "+eng, false, a.engineStatus)
	for _, op := range []string{enginecreds.OpReplace, enginecreds.OpRollback, enginecreds.OpFinish} {
		a.route(mux, "POST "+eng+"/"+op, true, a.engineRequest(op))
	}
	const auth = "/api/v1/settings/incident/authority"
	a.route(mux, "GET "+auth, false, a.authorityStatus)
	a.route(mux, "POST "+auth+"/begin", true, a.authorityDo(func(ctx context.Context, by audit.Actor, _ bool) (tlsauthority.Status, error) {
		return a.authority.Begin(ctx, by)
	}))
	a.route(mux, "POST "+auth+"/switch", true, a.authoritySwitch)
	a.route(mux, "POST "+auth+"/rollback", true, a.authorityDo(func(ctx context.Context, by audit.Actor, _ bool) (tlsauthority.Status, error) {
		return a.authority.Rollback(ctx, by)
	}))
	a.route(mux, "POST "+auth+"/finish", true, a.authorityDo(func(ctx context.Context, by audit.Actor, _ bool) (tlsauthority.Status, error) {
		return a.authority.Finish(ctx, by)
	}))
	a.route(mux, "POST "+auth+"/resend", true, a.authorityResend)
	a.route(mux, "POST "+auth+"/remove", true, a.authorityDo(func(ctx context.Context, by audit.Actor, _ bool) (tlsauthority.Status, error) {
		return a.authority.Remove(ctx, by)
	}))
}

func (a *API) remoteStatus(w http.ResponseWriter, r *http.Request) error {
	if a.remote == nil {
		return apperr.NotFound()
	}
	st, err := a.remote.Status(r.Context())
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"pending": st.Pending, "replacedAt": st.ReplacedAt, "connected": st.Connected})
	return nil
}

func (a *API) remoteDo(f func(context.Context, audit.Actor) error) httpapi.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) error {
		if a.remote == nil {
			return apperr.NotFound()
		}
		if err := f(r.Context(), httpapi.Actor(r)); err != nil {
			return err
		}
		return a.remoteStatus(w, r)
	}
}

type authorityView struct {
	Phase          string     `json:"phase"`
	BeganAt        *time.Time `json:"beganAt,omitempty"`
	Old            string     `json:"old,omitempty"`
	New            string     `json:"new,omitempty"`
	Agents         agentCount `json:"agents"`
	Total          int        `json:"total"`
	RestartPending bool       `json:"restartPending"`
	// Patch counts the EasyPatch agents by the authority they hold; they move by
	// themselves once the new authority is served.
	Patch patchCount `json:"patch"`
	// Removal is set after Finish, while the old authority is taken out of the
	// agents' trust.
	Removal *removalView `json:"removal,omitempty"`
}

type patchCount struct {
	Old   int `json:"old"`
	New   int `json:"new"`
	Other int `json:"other"`
}

type removalView struct {
	Old       string    `json:"old"`
	At        time.Time `json:"at"`
	Remaining int       `json:"remaining"`
	Total     int       `json:"total"`
}

type agentCount struct {
	OldOnly      int `json:"oldOnly"`
	Both         int `json:"both"`
	NewOnly      int `json:"newOnly"`
	NotReporting int `json:"notReporting"`
	Other        int `json:"other"`
}

func viewAuthority(s tlsauthority.Status) authorityView {
	v := authorityView{Phase: string(s.Phase), Old: s.Old, New: s.New, Total: s.Total, RestartPending: s.RestartPending,
		Agents: agentCount{s.Agents.OldOnly, s.Agents.Both, s.Agents.NewOnly, s.Agents.NotReporting, s.Agents.Other},
		Patch:  patchCount{s.Agents.Patch.Old, s.Agents.Patch.New, s.Agents.Patch.Other}}
	if r := s.Removal; r != nil {
		v.Removal = &removalView{Old: r.Old, At: r.At, Remaining: r.Remaining, Total: r.Total}
	}
	if !s.BeganAt.IsZero() {
		t := s.BeganAt
		v.BeganAt = &t
	}
	return v
}

func (a *API) authorityStatus(w http.ResponseWriter, r *http.Request) error {
	if a.authority == nil {
		return apperr.NotFound()
	}
	st, err := a.authority.Status(r.Context())
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, viewAuthority(st))
	return nil
}

func (a *API) authorityDo(f func(context.Context, audit.Actor, bool) (tlsauthority.Status, error)) httpapi.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) error {
		if a.authority == nil {
			return apperr.NotFound()
		}
		st, err := f(r.Context(), httpapi.Actor(r), false)
		if err != nil {
			return err
		}
		httpapi.WriteJSON(w, http.StatusOK, viewAuthority(st))
		return nil
	}
}

func (a *API) authoritySwitch(w http.ResponseWriter, r *http.Request) error {
	if a.authority == nil {
		return apperr.NotFound()
	}
	var in struct {
		Strand bool `json:"strand"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	st, err := a.authority.Switch(r.Context(), httpapi.Actor(r), in.Strand)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, viewAuthority(st))
	return nil
}

func (a *API) authorityResend(w http.ResponseWriter, r *http.Request) error {
	if a.authority == nil {
		return apperr.NotFound()
	}
	if err := a.authority.Resend(r.Context()); err != nil {
		return err
	}
	return a.authorityStatus(w, r)
}

type engineView struct {
	// Available: the host updater takes requests from the console.
	Available bool `json:"available"`
	// RequestID is the request this call filed, when it filed one.
	RequestID string `json:"requestId,omitempty"`
	// Last is the updater's report of the last request it acted on.
	Last *enginecreds.Result `json:"last,omitempty"`
}

func (a *API) engineStatus(w http.ResponseWriter, _ *http.Request) error {
	if a.engine == nil {
		return apperr.NotFound()
	}
	st, err := a.engine.Status()
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, engineView{Available: st.Available, Last: st.Last})
	return nil
}

func (a *API) engineRequest(op string) httpapi.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) error {
		if a.engine == nil {
			return apperr.NotFound()
		}
		var in struct {
			Statements bool `json:"statements"`
			KeyRing    bool `json:"keyRing"`
		}
		if op == enginecreds.OpReplace {
			if err := httpapi.DecodeJSON(w, r, &in); err != nil {
				return err
			}
		}
		id, err := a.engine.Request(r.Context(), httpapi.Actor(r), op, in.Statements, in.KeyRing)
		if err != nil {
			return err
		}
		st, err := a.engine.Status()
		if err != nil {
			return err
		}
		httpapi.WriteJSON(w, http.StatusAccepted, engineView{Available: st.Available, RequestID: id, Last: st.Last})
		return nil
	}
}
