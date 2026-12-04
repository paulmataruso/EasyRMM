// Package namemoveapi exposes moving agents to a new name (ADR-0061, slice 4):
// the moves so far, starting one and moving back. Every route needs
// settings.manage; starting and moving back also need step-up authentication.
// No response carries a key.
package namemoveapi

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/namemoves"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// API serves the routes.
type API struct {
	svc *namemoves.Service
	// env is the pair .env names: the primary pair while there has been no
	// move.
	env      namemoves.Pair
	sessions *httpapi.Sessions
	// addresses are the console addresses this server is configured to answer on.
	addresses []string
	// remote says whether remote access (MeshCentral) is on, so that step 2
	// exists (ADR-0061, slice 5).
	remote bool
	// agents updates the agents that are behind (step 1's gate offers it).
	agents AgentUpdater
	// serverID is this server's ID in the records of .env pairs.
	serverID string
}

// AgentUpdater asks every outdated agent to update itself.
type AgentUpdater interface {
	RequestAll(ctx context.Context, c access.Caller) (int, error)
}

// WithAgents gives the service that updates agents, for step 1's gate.
func (a *API) WithAgents(u AgentUpdater) *API {
	a.agents = u
	return a
}

// WithServerID gives this server's ID, to mark its record among the others.
func (a *API) WithServerID(id string) *API {
	a.serverID = id
	return a
}

// New builds the API; sessions asks for the step-up.
func New(svc *namemoves.Service, env namemoves.Pair, sessions *httpapi.Sessions) *API {
	return &API{svc: svc, env: env, sessions: sessions}
}

// WithAddresses gives the console addresses the server is configured on, which
// the page offers as places to move to.
func (a *API) WithAddresses(addresses []string) *API {
	a.addresses = addresses
	return a
}

// WithRemote says that remote access is on, so that the page offers step 2.
func (a *API) WithRemote(on bool) *API {
	a.remote = on
	return a
}

const base = "/api/v1/settings/names"

// Register mounts the routes.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, stepUp bool, h httpapi.HandlerFunc) {
		var handler http.Handler = httpapi.Handle(h) //nolint:staticcheck // the step-up wrapper returns the interface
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
	r("GET "+base, false, a.status)
	r("POST "+base+"/move", true, a.move)
	r("POST "+base+"/move-back", true, a.back)
	r("POST "+base+"/remote", true, a.moveRemote)
	r("POST "+base+"/redirect", true, a.redirect)
	r("POST "+base+"/remove", true, a.removeOld)
	r("POST "+base+"/update-agents", true, a.updateAgents)
	r("POST "+base+"/move-to-env", true, a.moveToEnv)
	r("POST "+base+"/forget-server", true, a.forgetServer)
}

type moveBody struct {
	Console string `json:"console"`
	Mesh    string `json:"mesh"`
	// Anyway starts the move over the list of agents that cannot follow it.
	Anyway bool `json:"anyway"`
}

// startState is step 1's gate (ADR-0061).
type startState struct {
	// Blockers is what step 1 waits for; Start anyway overrides it.
	Blockers []string `json:"blockers"`
	// Devices are the computers whose agent cannot follow a move, at most 100;
	// Total counts them all.
	Devices []namemoves.Incapable `json:"devices"`
	Total   int                   `json:"total"`
}

// Env states: what the pair in this server's .env is to the primary.
const (
	envMatch = "match" // the same pair, or nothing differs
	envWrite = "write" // a move left the old pair in .env: the page shows the lines to write
	envOffer = "offer" // a pair no move explains: offered, never acted on by itself
	envLater = "later" // a move is in progress and .env names something else: offered when it ends
)

// envState is what this server's .env names (ADR-0061, "Names in .env"). The
// server never changes it; the lines are for the person who does.
type envState struct {
	State   string                   `json:"state"`
	Console string                   `json:"console"`
	Mesh    string                   `json:"mesh,omitempty"`
	Lines   []string                 `json:"lines"`
	Servers []namemoves.ServerRecord `json:"servers"`
}

func (a *API) envStatus(ctx context.Context, moves []namemoves.Move, primary namemoves.Pair) (envState, error) {
	st := envState{State: envMatch, Console: a.env.Console, Mesh: a.env.Mesh, Lines: []string{}}
	servers, err := a.svc.Servers(ctx)
	if err != nil {
		return st, err
	}
	st.Servers = servers
	if a.env.Console == primary.Console {
		return st, nil
	}
	m := openMove(moves)
	switch {
	case m != nil && m.From.Console == a.env.Console:
		st.State = envWrite
		st.Lines = []string{"EASYRMM_PUBLIC_URL=" + primary.Console}
		if primary.Mesh != "" {
			st.Lines = append(st.Lines, "EASYRMM_MESH_PUBLIC_URL="+primary.Mesh)
		}
	case m != nil && m.RemovedAt == nil:
		st.State = envLater
	default:
		st.State = envOffer
	}
	return st, nil
}

func (a *API) status(w http.ResponseWriter, r *http.Request) error {
	moves, primary, err := a.svc.Status(r.Context(), a.env)
	if err != nil {
		return err
	}
	if moves == nil {
		moves = []namemoves.Move{}
	}
	moved, total, err := a.svc.Progress(r.Context(), primary.Console)
	if err != nil {
		return err
	}
	addresses := a.addresses
	if addresses == nil {
		addresses = []string{}
	}
	remote := a.remoteStatus(moves)
	redirect, err := a.redirectStatus(r.Context(), moves)
	if err != nil {
		return err
	}
	removal, err := a.removalStatus(r.Context(), moves)
	if err != nil {
		return err
	}
	failures := []namemoves.Failure{}
	if open := openMove(moves); open != nil {
		if failures, err = a.svc.Failures(r.Context(), open.StartedAt, primary.Console); err != nil {
			return err
		}
	}
	start := startState{Blockers: []string{}}
	if start.Devices, start.Total, err = namemoves.IncapableAgents(r.Context(), a.svc.DB(), time.Now()); err != nil {
		return err
	}
	if start.Total > 0 {
		if start.Blockers, err = a.svc.StartBlocking(r.Context()); err != nil {
			return err
		}
	}
	env, err := a.envStatus(r.Context(), moves, primary)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{
		"start": start, "env": env, "serverId": a.serverID,
		"primary": primary, "moves": moves, "generation": namemoves.Generation(moves),
		"addresses": addresses, "devices": map[string]int{"moved": moved, "total": total},
		"remote": remote, "failures": failures, "redirect": redirect, "removal": removal,
	})
	return nil
}

// Step 2's states (ADR-0061, slice 5).
const (
	remoteOff    = "off"     // remote access is not on, so there is no step 2
	remoteIdle   = "idle"    // no move in progress
	remoteNoName = "no_name" // the move names no remote access address
	remoteReady  = "ready"   // step 2 can be taken
	remoteDone   = "done"    // MeshCentral is on the move's name
)

type remoteState struct {
	State string `json:"state"`
	// Name is the MeshCentral origin MeshCentral is on, or would move to.
	Name string     `json:"name,omitempty"`
	At   *time.Time `json:"movedAt,omitempty"`
	// WaitUntil is when MeshCentral may move again, when it moved less than
	// ten minutes ago.
	WaitUntil *time.Time `json:"waitUntil,omitempty"`
}

func openMove(moves []namemoves.Move) *namemoves.Move {
	for i := len(moves) - 1; i >= 0; i-- {
		if moves[i].MovedBack == nil {
			return &moves[i]
		}
	}
	return nil
}

func (a *API) remoteStatus(moves []namemoves.Move) remoteState {
	if !a.remote {
		return remoteState{State: remoteOff}
	}
	m := openMove(moves)
	switch {
	case m == nil:
		return remoteState{State: remoteIdle}
	case m.To.Mesh == "":
		return remoteState{State: remoteNoName}
	}
	st := remoteState{State: remoteReady, Name: m.To.Mesh}
	if m.RemoteAt != nil {
		st.State, st.At = remoteDone, m.RemoteAt
	}
	var last time.Time
	for _, o := range moves {
		if o.RemoteAt == nil {
			continue
		}
		if t := *o.RemoteAt; t.After(last) {
			last = t
		}
		if o.MovedBack != nil && o.MovedBack.After(last) {
			last = *o.MovedBack
		}
	}
	if !last.IsZero() && time.Since(last) < namemoves.MeshGap {
		w := last.Add(namemoves.MeshGap)
		st.WaitUntil = &w
	}
	return st
}

// redirectState is step 4: the old console names send browsers to the new one
// (ADR-0061, slice 6).
type redirectState struct {
	// State is "idle" (no move), "ready" or "done".
	State string     `json:"state"`
	At    *time.Time `json:"redirectAt,omitempty"`
	// Blockers is what step 4 waits for; Redirect anyway overrides it.
	Blockers []string `json:"blockers"`
}

func (a *API) redirectStatus(ctx context.Context, moves []namemoves.Move) (redirectState, error) {
	st := redirectState{State: "idle", Blockers: []string{}}
	m := openMove(moves)
	if m == nil {
		return st, nil
	}
	st.State = "ready"
	if m.RedirectAt != nil {
		st.State, st.At = "done", m.RedirectAt
		return st, nil
	}
	reasons, err := a.svc.Blocking(ctx, m.To)
	if err != nil {
		return st, err
	}
	if reasons != nil {
		st.Blockers = reasons
	}
	return st, nil
}

// removalState is step 5: the old names are no longer served (slice 8).
type removalState struct {
	// State is "idle" (no move or step 4 not taken), "ready" or "done".
	State     string     `json:"state"`
	RemovedAt *time.Time `json:"removedAt,omitempty"`
	// Reasons and Devices are what step 5 waits for; Remove anyway overrides.
	Reasons []string              `json:"reasons"`
	Devices []namemoves.OldDevice `json:"devices"`
	// Names are the names that stop being served.
	Names []string `json:"names"`
}

func (a *API) removalStatus(ctx context.Context, moves []namemoves.Move) (removalState, error) {
	st := removalState{State: "idle", Reasons: []string{}, Devices: []namemoves.OldDevice{}, Names: []string{}}
	m := openMove(moves)
	if m == nil {
		return st, nil
	}
	console, mesh := namemoves.OldNames(moves, a.env)
	st.Names = append(console, mesh...)
	if st.Names == nil {
		st.Names = []string{}
	}
	if m.RemovedAt != nil {
		st.State, st.RemovedAt = "done", m.RemovedAt
		return st, nil
	}
	if m.RedirectAt == nil {
		return st, nil
	}
	st.State = "ready"
	p, err := a.svc.PendingRemoval(ctx)
	if err != nil {
		return st, err
	}
	st.Reasons, st.Devices = p.Reasons, p.Devices
	return st, nil
}

func (a *API) removeOld(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		Anyway bool `json:"anyway"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	m, err := a.svc.RemoveOld(r.Context(), httpapi.Actor(r), in.Anyway)
	if err != nil {
		return mapErr(err)
	}
	httpapi.WriteJSON(w, http.StatusAccepted, m)
	return nil
}

func (a *API) redirect(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		Anyway bool `json:"anyway"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	m, err := a.svc.MoveRedirect(r.Context(), httpapi.Actor(r), in.Anyway)
	if err != nil {
		return mapErr(err)
	}
	httpapi.WriteJSON(w, http.StatusAccepted, m)
	return nil
}

func (a *API) moveRemote(w http.ResponseWriter, r *http.Request) error {
	if !a.remote {
		return conflict("remote_off", "Remote access is not turned on in this deployment.")
	}
	var in struct {
		Confirm bool `json:"confirm"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if !in.Confirm {
		return httpapi.BadRequest("Confirm that open remote sessions end when MeshCentral restarts.")
	}
	m, err := a.svc.MoveRemote(r.Context(), httpapi.Actor(r))
	if err != nil {
		return mapErr(err)
	}
	httpapi.WriteJSON(w, http.StatusAccepted, m)
	return nil
}

func (a *API) move(w http.ResponseWriter, r *http.Request) error {
	var in moveBody
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	return a.start(w, r, namemoves.Pair{Console: in.Console, Mesh: in.Mesh}, in.Anyway)
}

func (a *API) start(w http.ResponseWriter, r *http.Request, to namemoves.Pair, anyway bool) error {
	begin := a.svc.Start
	if anyway {
		begin = a.svc.StartAnyway
	}
	m, err := begin(r.Context(), httpapi.Actor(r), a.env, to, "console")
	if err != nil {
		return mapErr(err)
	}
	httpapi.WriteJSON(w, http.StatusAccepted, m)
	return nil
}

// moveToEnv is the move to the pair this server's .env names, offered when
// nothing else explains it. It is an ordinary step 1 with its gates.
func (a *API) moveToEnv(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		Anyway bool `json:"anyway"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	return a.start(w, r, a.env, in.Anyway)
}

func (a *API) updateAgents(w http.ResponseWriter, r *http.Request) error {
	if a.agents == nil {
		return conflict("unavailable", "Agents cannot be updated from here in this deployment.")
	}
	n, err := a.agents.RequestAll(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, map[string]int{"asked": n})
	return nil
}

func (a *API) forgetServer(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		ID string `json:"id"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if in.ID == a.serverID {
		return conflict("own_server", "That is this server.")
	}
	if err := a.svc.ForgetServer(r.Context(), httpapi.Actor(r), in.ID); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		return mapErr(err)
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) back(w http.ResponseWriter, r *http.Request) error {
	m, err := a.svc.Back(r.Context(), httpapi.Actor(r))
	if err != nil {
		return mapErr(err)
	}
	httpapi.WriteJSON(w, http.StatusAccepted, m)
	return nil
}

func conflict(code, msg string) error {
	return &httpapi.Error{Status: http.StatusConflict, Code: code, Message: msg}
}

func mapErr(err error) error {
	var blocked *namemoves.BlockedError
	if errors.As(err, &blocked) {
		return conflict("blocked", "The step is waiting: "+strings.Join(blocked.Reasons, "; ")+".")
	}
	switch {
	case errors.Is(err, namemoves.ErrFinished):
		return conflict("finished", "The old name was removed. The move is finished.")
	case errors.Is(err, namemoves.ErrNotYet):
		return conflict("not_yet", "Send browsers to the new name first (step 4).")
	case errors.Is(err, namemoves.ErrRedirected):
		return conflict("redirected", "Browsers are sent to the new name already.")
	case errors.Is(err, namemoves.ErrInvalid):
		return httpapi.BadRequest("Give the new name as an https address, such as https://rmm.example.com.")
	case errors.Is(err, namemoves.ErrSame):
		return conflict("same", "Agents already use that name.")
	case errors.Is(err, namemoves.ErrNotServed):
		return conflict("not_served", "This server does not serve agents on that address yet. Add the name first (Settings, certificates).")
	case errors.Is(err, namemoves.ErrHeld):
		return conflict("held", "The server is being upgraded or rolled back. Try again when it has finished.")
	case errors.Is(err, namemoves.ErrNoMove):
		return conflict("no_move", "Move the agents first (step 1).")
	case errors.Is(err, namemoves.ErrNoMesh):
		return conflict("no_mesh", "This move names no remote access address. Move back and start the move again with one.")
	case errors.Is(err, namemoves.ErrRemoteDone):
		return conflict("remote_done", "Remote access has moved already.")
	case errors.Is(err, namemoves.ErrBadMesh):
		return conflict("bad_mesh", "The remote access name must contain a dot and be on the same site as the console's name.")
	case errors.Is(err, namemoves.ErrTooSoon):
		return conflict("too_soon", "Remote access moved less than 10 minutes ago. Wait, then try again.")
	case errors.Is(err, namemoves.ErrNotStale):
		return conflict("not_stale", "That server was seen in the last 30 days.")
	case errors.Is(err, namemoves.ErrNothing):
		return conflict("nothing", strings.TrimPrefix(err.Error(), "namemoves: "))
	}
	return err
}
