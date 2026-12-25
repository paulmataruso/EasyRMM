// Package auditapi exposes the audit log.
package auditapi

import (
	"context"
	"errors"
	"net/http"
	"strconv"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Restorer ends the audit log's restricted state (ADR-0062).
type Restorer interface {
	Restore(ctx context.Context, o audit.RestoredOptions, stopForwarding bool) (audit.RestoreOutcome, error)
}

// API serves the audit routes.
type API struct {
	log      *audit.Logger
	restorer Restorer
	sessions *httpapi.Sessions
}

// New builds the API. restorer and sessions serve ending the restricted state.
func New(log *audit.Logger, restorer Restorer, sessions *httpapi.Sessions) *API {
	return &API{log: log, restorer: restorer, sessions: sessions}
}

// Register mounts the routes.
func (a *API) Register(mux *http.ServeMux) {
	mux.Handle("GET /api/v1/audit", httpapi.RequireActive(httpapi.Handle(a.list)))
	mux.Handle("GET /api/v1/audit/verify", httpapi.RequireActive(httpapi.Handle(a.verify)))
	mux.Handle("GET /api/v1/audit/state", httpapi.RequireActive(httpapi.Handle(a.state)))
	// Ending the restricted state needs settings.manage everywhere (super
	// administrators) and step-up, since it writes the log's restore record.
	mux.Handle("POST /api/v1/audit/restored", httpapi.RequireActive(httpapi.Handle(func(w http.ResponseWriter, r *http.Request) error {
		if !httpapi.Can(r, rbac.PermSettingsManage, rbac.Resource{}) {
			return apperr.Forbidden()
		}
		a.sessions.RequireStepUp(httpapi.Handle(a.restored)).ServeHTTP(w, r)
		return nil
	})))
}

// stateView says whether the log is restricted, and why.
type stateView struct {
	Restricted bool   `json:"restricted"`
	Reason     string `json:"reason,omitempty"`
}

// state is read by the audit page, to show its banner.
func (a *API) state(w http.ResponseWriter, r *http.Request) error {
	id := httpapi.IdentityFrom(r.Context())
	scope := Scope(id.Principal)
	if !scope.All && len(scope.Orgs) == 0 && len(scope.Sites) == 0 {
		return apperr.Forbidden()
	}
	reason := a.log.Restricted()
	httpapi.WriteJSON(w, http.StatusOK, stateView{Restricted: reason != "", Reason: reason})
	return nil
}

// restoredInput is the body of POST /api/v1/audit/restored: the options of
// `easyrmm-server audit restored`, and `audit stop-forwarding`.
type restoredInput struct {
	// Discarded is "<id>:<hash>" or "<id>:none", as `audit head` prints it.
	Discarded      string `json:"discarded"`
	ResumesAfter   *int64 `json:"resumesAfter"`
	Force          bool   `json:"force"`
	StopForwarding bool   `json:"stopForwarding"`
}

func (a *API) restored(w http.ResponseWriter, r *http.Request) error {
	var in restoredInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	var o audit.RestoredOptions
	o.Force = in.Force
	o.ResumesAfter = in.ResumesAfter
	if o.ResumesAfter != nil && *o.ResumesAfter < 0 {
		return apperr.Invalid("resumesAfter", "must be 0 or more")
	}
	if d := strings.TrimSpace(in.Discarded); d != "" {
		h, err := audit.ParseHead(d)
		if err != nil {
			return apperr.Invalid("discarded", err.Error())
		}
		o.Discarded = &h
	}
	if a.restorer == nil {
		return audit.ErrNotRestricted
	}
	out, err := a.restorer.Restore(r.Context(), o, in.StopForwarding)
	var oe *audit.OptionError
	if errors.As(err, &oe) {
		return apperr.Invalid(oe.Field, oe.Msg)
	}
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

// Scope returns the database scope in which the caller may read the audit
// log: only where they hold audit.view, which is narrower than where they
// can see devices.
func Scope(p *rbac.Principal) database.Scope {
	sc := p.Scope(rbac.PermAuditView)
	return database.Scope{All: sc.All, Orgs: sc.Orgs, Sites: sc.Sites}
}

func (a *API) list(w http.ResponseWriter, r *http.Request) error {
	id := httpapi.IdentityFrom(r.Context())
	scope := Scope(id.Principal)
	if !scope.All && len(scope.Orgs) == 0 && len(scope.Sites) == 0 {
		return apperr.Forbidden()
	}
	org, err := httpapi.QueryID(r, "organizationId")
	if err != nil {
		return err
	}
	actor, err := httpapi.QueryID(r, "actorId")
	if err != nil {
		return err
	}
	device, err := httpapi.QueryID(r, "deviceId")
	if err != nil {
		return err
	}
	before, err := httpapi.QueryInt(r, "before", 0, 0, 1<<62)
	if err != nil {
		return err
	}
	limit, err := httpapi.QueryCount(r, "limit", 100, 1, 500)
	if err != nil {
		return err
	}
	action := strings.TrimSpace(r.URL.Query().Get("action"))
	if action != "" && (len(action) > 100 || !validAction(action)) {
		return apperr.Invalid("action", "must be an action name or prefix, such as user or user.invite")
	}
	actorType := audit.ActorType(r.URL.Query().Get("actorType"))
	switch actorType {
	case "", audit.ActorUser, audit.ActorAgent, audit.ActorSystem:
	default:
		return apperr.Invalid("actorType", "must be user, agent or system")
	}
	entries, err := a.log.List(r.Context(), scope, audit.Query{
		OrganizationID: org, ActorID: actor, DeviceID: device, ActionPrefix: action, ActorType: actorType, Before: before, Limit: limit + 1,
	})
	if err != nil {
		return err
	}
	next := ""
	if len(entries) > limit {
		entries = entries[:limit]
		next = strconv.FormatInt(entries[len(entries)-1].ID, 10)
	}
	if entries == nil {
		entries = []audit.Entry{}
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[audit.Entry]{Items: entries, Next: next})
	return nil
}

// validAction accepts action names and prefixes: lower-case words separated
// by dots, with digits and underscores inside words.
func validAction(s string) bool {
	for i, c := range s {
		switch {
		case c >= 'a' && c <= 'z', c >= '0' && c <= '9' && i > 0, c == '.' && i > 0, c == '_' && i > 0:
		default:
			return false
		}
	}
	return true
}

// verify recomputes the hash chain. It is limited to platform-wide auditors
// because the chain spans every tenant.
func (a *API) verify(w http.ResponseWriter, r *http.Request) error {
	id := httpapi.IdentityFrom(r.Context())
	if !id.Principal.CanGlobal(rbac.PermAuditView) {
		return apperr.Forbidden()
	}
	after, err := httpapi.QueryInt(r, "after", 0, 0, 1<<62)
	if err != nil {
		return err
	}
	limit, err := httpapi.QueryCount(r, "limit", 100_000, 1, 1_000_000)
	if err != nil {
		return err
	}
	res, err := a.log.Verify(r.Context(), after, limit)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, res)
	return nil
}
