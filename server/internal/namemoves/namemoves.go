// Package namemoves records moves of the deployment from one name pair to
// another and says where each agent should be (ADR-0061, slice 4).
//
// A move changes which pair is the primary; agents on any other pair the
// deployment has used are offered a signed instruction to move to it as they
// check in (agents.Service.MoveInstruction), and each decides by its own
// address check. Starting or reversing a move is serialized against the
// updater's rollback: inside the move's advisory lock the hold file must not
// exist.
package namemoves

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/config"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/updater"
)

// Errors a caller maps to answers.
var (
	ErrInvalid   = errors.New("namemoves: not an https address such as https://rmm.example.com")
	ErrSame      = errors.New("namemoves: that is the name agents already use")
	ErrNotServed = errors.New("namemoves: this server does not serve agents on that address yet")
	ErrHeld      = errors.New("namemoves: the server is held for an upgrade or rollback; try again when it ends")
	ErrNothing   = errors.New("namemoves: there is no move to move back")
	// Step 2 (slice 5).
	ErrNoMove     = errors.New("namemoves: there is no move in progress; move agents first")
	ErrNoMesh     = errors.New("namemoves: this move names no remote access address")
	ErrRemoteDone = errors.New("namemoves: remote access has moved already")
	ErrBadMesh    = errors.New("namemoves: the remote access name must contain a dot and be on the same site as the console's name")
	ErrTooSoon    = errors.New("namemoves: remote access moved less than 10 minutes ago; wait before moving it again or back")
	// Step 4 (slice 6).
	ErrRedirected = errors.New("namemoves: browsers are sent to the new name already")
	// Step 5 (slice 8).
	ErrFinished = errors.New("namemoves: the old name was removed; the move is finished")
	ErrNotYet   = errors.New("namemoves: remove the old name only after the browsers are redirected (step 4)")
)

// BlockedError is step 4 refused because something is not ready; Anyway
// overrides it.
type BlockedError struct{ Reasons []string }

func (e *BlockedError) Error() string {
	return "namemoves: step 4 is waiting: " + strings.Join(e.Reasons, "; ")
}

// MeshGap is the least time between MeshCentral's move to a new name and its
// move back, and the reverse: MeshCentral reads the certificate agents see
// as it starts, and ADR-0055 holds a change of its name until it has.
const MeshGap = 10 * time.Minute

// moveLock is the advisory lock steps of a move and a rollback's check share.
const moveLock = int64(0x6e61_6d65_6d76) // "namemv"

// Pair is a console name and its MeshCentral name, as origins. Mesh is empty
// without remote access.
type Pair struct {
	Console string `json:"console"`
	Mesh    string `json:"mesh,omitempty"`
}

// Move is one row.
type Move struct {
	ID         uuid.UUID  `json:"id"`
	Generation int64      `json:"generation"`
	From       Pair       `json:"from"`
	To         Pair       `json:"to"`
	StartedAt  time.Time  `json:"startedAt"`
	StartedBy  *uuid.UUID `json:"startedBy,omitempty"`
	Via        string     `json:"via"`
	MovedBack  *time.Time `json:"movedBackAt,omitempty"`
	// RemoteAt is when step 2 moved MeshCentral to To.Mesh (ADR-0061, slice
	// 5); nil while MeshCentral is where it was.
	RemoteAt *time.Time `json:"remoteMovedAt,omitempty"`
	// RedirectAt is when step 4 began sending browsers from the old console
	// names to the new one (slice 6).
	RedirectAt *time.Time `json:"redirectAt,omitempty"`
	// RemovedAt is when step 5 retired the old names: they are no longer
	// served, and the move is finished (slice 8).
	RemovedAt *time.Time `json:"removedAt,omitempty"`
}

// Deps is what the service needs.
type Deps struct {
	DB    *database.DB
	Audit *audit.Logger
	// HoldDir is the updater's status directory, whose hold file a step
	// checks inside the lock; empty checks nothing.
	HoldDir string
	// Served says whether this server serves agents on the origin (a name it
	// holds a certificate for): a move to anything else is refused.
	Served func(origin string) bool
	// Now is the clock; nil is time.Now.
	Now func() time.Time
	// Env is the pair .env names, the primary until the first move.
	Env Pair
	// Blockers lists what step 4 waits for before the old console name sends
	// browsers to the new one: providers not confirmed there, and from slice
	// 7 people whose only second factor is a key that has not worked there.
	// Nil lists nothing.
	Blockers func(ctx context.Context, to Pair) ([]string, error)
	// StartBlockers lists what step 1 waits for: computers seen lately whose
	// agent cannot follow a move (see GateStart). StartAnyway overrides it. Nil
	// lists nothing.
	StartBlockers func(ctx context.Context, to Pair) ([]string, error)
	// OnChange is called after a notification that a move changed (Listen); nil
	// calls nothing.
	OnChange func()
}

// Service reads and writes moves.
type Service struct {
	d Deps

	mu     sync.Mutex
	loaded time.Time
	rows   []Move
	// listening is true while Listen holds a connection, which drops the cache
	// at every change: it then lasts cacheListening.
	listening atomic.Bool
}

// New returns a Service.
func New(d Deps) *Service { return &Service{d: d} }

func (s *Service) now() time.Time {
	if s.d.Now != nil {
		return s.d.Now().UTC()
	}
	return time.Now().UTC()
}

// cacheFor bounds how stale a heartbeat's view of the moves may be while the
// server does not listen for changes (Listen).
const cacheFor = 5 * time.Second

// List returns every move, oldest first.
func (s *Service) List(ctx context.Context) ([]Move, error) {
	var out []Move
	err := s.d.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) (err error) {
		out, err = list(ctx, tx)
		return err
	})
	return out, err
}

func list(ctx context.Context, tx pgx.Tx) ([]Move, error) {
	rows, err := tx.Query(ctx, `SELECT id, generation, from_console, coalesce(from_mesh, ''), to_console, coalesce(to_mesh, ''),
		started_at, started_by, started_via, moved_back_at, remote_moved_at, redirect_at, removed_at FROM name_moves ORDER BY started_at, id`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Move
	for rows.Next() {
		var m Move
		if err := rows.Scan(&m.ID, &m.Generation, &m.From.Console, &m.From.Mesh, &m.To.Console, &m.To.Mesh,
			&m.StartedAt, &m.StartedBy, &m.Via, &m.MovedBack, &m.RemoteAt, &m.RedirectAt, &m.RemovedAt); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

// snapshot is the moves as of a few seconds ago.
func (s *Service) snapshot(ctx context.Context) ([]Move, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	keep := cacheFor
	if s.listening.Load() {
		keep = cacheListening
	}
	if !s.loaded.IsZero() && s.now().Sub(s.loaded) < keep {
		return s.rows, nil
	}
	rows, err := s.List(ctx)
	if err != nil {
		return nil, err
	}
	s.rows, s.loaded = rows, s.now()
	return rows, nil
}

func (s *Service) forget() {
	s.mu.Lock()
	s.loaded = time.Time{}
	s.mu.Unlock()
}

// Primary returns the pair agents are to use: the target of the last move not
// moved back, else the pair the earliest move left. ok is false while there
// has been no move; the caller then uses the pair .env names.
func Primary(moves []Move) (Pair, bool) {
	for i := len(moves) - 1; i >= 0; i-- {
		if moves[i].MovedBack == nil {
			return moves[i].To, true
		}
	}
	if len(moves) > 0 {
		return moves[0].From, true
	}
	return Pair{}, false
}

// Generation is the largest move generation, 0 with no move.
func Generation(moves []Move) int64 {
	var g int64
	for _, m := range moves {
		g = max(g, m.Generation)
	}
	return g
}

// Target says where an agent that reached the server on origin should be: the
// primary console, and the time of the last change of it, which orders the
// instruction. ok is false when the agent is where it should be, when
// origin was never part of a move, or when there has been no move.
func Target(moves []Move, origin string) (to string, issuedAt time.Time, ok bool) {
	p, any := Primary(moves)
	if !any || origin == p.Console {
		return "", time.Time{}, false
	}
	old := false
	for _, m := range moves {
		if m.From.Console == origin || m.To.Console == origin {
			old = true
		}
		if m.StartedAt.After(issuedAt) {
			issuedAt = m.StartedAt
		}
		if m.MovedBack != nil && m.MovedBack.After(issuedAt) {
			issuedAt = m.MovedBack.UTC()
		}
	}
	if !old {
		return "", time.Time{}, false
	}
	return p.Console, issuedAt.UTC(), true
}

// TargetFor is Target over the cached moves, for a heartbeat.
func (s *Service) TargetFor(ctx context.Context, origin string) (string, time.Time, bool, error) {
	moves, err := s.snapshot(ctx)
	if err != nil {
		return "", time.Time{}, false, err
	}
	to, at, ok := Target(moves, origin)
	return to, at, ok, nil
}

// PrimaryName is the console name the deployment presents: the target of the
// last move not moved back, else the first configured address (Deps.Env). It
// reads the cached moves, and falls back to the first address when they cannot
// be read, so that a link or a command is never empty.
func (s *Service) PrimaryName() string {
	moves, err := s.snapshot(context.Background())
	if err == nil {
		if p, ok := Primary(moves); ok && p.Console != "" {
			return p.Console
		}
	}
	return s.d.Env.Console
}

// Progress counts the devices whose agent last reached the server on the
// primary console name (moved) among those with an agent that has not been
// uninstalled (total).
func (s *Service) Progress(ctx context.Context, primary string) (moved, total int, err error) {
	err = s.d.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FILTER (WHERE agent_last_origin = $1), count(*)
			FROM devices WHERE agent_public_key IS NOT NULL AND agent_uninstalled_at IS NULL`, primary).Scan(&moved, &total)
	})
	return moved, total, err
}

// Status returns the moves and the primary pair (the one .env names when
// there has been no move, which the caller gives as env).
func (s *Service) Status(ctx context.Context, env Pair) (moves []Move, primary Pair, err error) {
	moves, err = s.List(ctx)
	if err != nil {
		return nil, Pair{}, err
	}
	if p, ok := Primary(moves); ok {
		return moves, p, nil
	}
	return moves, env, nil
}

// Origin returns s as an origin the agents move to, or ErrInvalid.
func Origin(s string) (string, error) {
	o, err := agentproto.MoveTarget(s)
	if err != nil {
		return "", ErrInvalid
	}
	return o, nil
}

// nextGeneration is the larger of the time in milliseconds and the last
// generation plus one, so that it never goes backwards, even across a restore.
func nextGeneration(last int64, now time.Time) int64 {
	return max(now.UnixMilli(), last+1)
}

func (s *Service) held() bool {
	if s.d.HoldDir == "" {
		return false
	}
	// The file itself, not the flag the server refreshes every second.
	_, err := os.Stat(filepath.Join(s.d.HoldDir, updater.HoldFile))
	return err == nil || !errors.Is(err, os.ErrNotExist)
}

// Start moves agents to the pair to, from the primary pair (env when there has
// been no move). The new console name must be one this server serves agents
// on. via is "console" or "host".
func (s *Service) Start(ctx context.Context, actor audit.Actor, env, to Pair, via string) (Move, error) {
	return s.start(ctx, actor, env, to, via, false)
}

// StartAnyway is Start over the list of computers whose agent cannot follow
// the move ("Start anyway"): those stay on the old name until they are
// updated or moved by hand.
func (s *Service) StartAnyway(ctx context.Context, actor audit.Actor, env, to Pair, via string) (Move, error) {
	return s.start(ctx, actor, env, to, via, true)
}

func (s *Service) start(ctx context.Context, actor audit.Actor, env, to Pair, via string, anyway bool) (Move, error) {
	console, err := Origin(to.Console)
	if err != nil {
		return Move{}, err
	}
	mesh := ""
	if to.Mesh != "" {
		if mesh, err = Origin(to.Mesh); err != nil {
			return Move{}, err
		}
	}
	if s.d.Served != nil && !s.d.Served(console) {
		return Move{}, ErrNotServed
	}
	var m Move
	err = s.d.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, moveLock); err != nil {
			return err
		}
		if s.held() {
			return ErrHeld
		}
		moves, err := list(ctx, tx)
		if err != nil {
			return err
		}
		from := env
		if p, ok := Primary(moves); ok {
			from = p
		}
		if from.Console == console {
			return ErrSame
		}
		if !anyway && s.d.StartBlockers != nil {
			reasons, err := s.d.StartBlockers(ctx, Pair{Console: console, Mesh: mesh})
			if err != nil {
				return err
			}
			if len(reasons) > 0 {
				return &BlockedError{Reasons: reasons}
			}
		}
		m = Move{ID: uuid.New(), Generation: nextGeneration(Generation(moves), s.now()),
			From: from, To: Pair{Console: console, Mesh: mesh}, StartedAt: s.now(), Via: via}
		if actor.Type == audit.ActorUser {
			id := actor.ID
			m.StartedBy = &id
		}
		if _, err := tx.Exec(ctx, `INSERT INTO name_moves (id, generation, from_console, from_mesh, to_console, to_mesh, started_by, started_via, started_at)
			VALUES ($1, $2, $3, NULLIF($4, ''), $5, NULLIF($6, ''), $7, $8, $9)`,
			m.ID, m.Generation, m.From.Console, m.From.Mesh, m.To.Console, m.To.Mesh, m.StartedBy, m.Via, m.StartedAt); err != nil {
			return err
		}
		return s.record(ctx, tx, actor, "names.move_started", m)
	})
	if err == nil {
		s.forget()
	}
	return m, err
}

// Back moves agents back to the pair the last move not moved back left. The
// old pair is still trusted and served: nothing is undone at providers.
func (s *Service) Back(ctx context.Context, actor audit.Actor) (Move, error) {
	var m Move
	err := s.d.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, moveLock); err != nil {
			return err
		}
		if s.held() {
			return ErrHeld
		}
		moves, err := list(ctx, tx)
		if err != nil {
			return err
		}
		idx := -1
		for i := len(moves) - 1; i >= 0; i-- {
			if moves[i].MovedBack == nil {
				idx = i
				break
			}
		}
		if idx < 0 {
			return ErrNothing
		}
		m = moves[idx]
		if m.RemovedAt != nil {
			return ErrFinished
		}
		if m.RemoteAt != nil && s.now().Sub(*m.RemoteAt) < MeshGap {
			return ErrTooSoon
		}
		// A move back changes the primary, so it takes a new generation.
		gen := nextGeneration(Generation(moves), s.now())
		at := s.now()
		if at.Before(m.StartedAt) {
			at = m.StartedAt
		}
		m.MovedBack = &at
		var by *uuid.UUID
		if actor.Type == audit.ActorUser {
			id := actor.ID
			by = &id
		}
		// The row takes the new generation, so that the newest change of the
		// primary is always the largest value.
		if _, err := tx.Exec(ctx, `UPDATE name_moves SET moved_back_at = $2, moved_back_by = $3, generation = $4 WHERE id = $1`,
			m.ID, at, by, gen); err != nil {
			return err
		}
		m.Generation = gen
		return s.record(ctx, tx, actor, "names.move_back", m)
	})
	if err == nil {
		s.forget()
	}
	return m, err
}

// MeshActive is the MeshCentral origin MeshCentral serves under: env's until a
// move's step 2 has been taken, then that move's, and env's again when it was
// moved back. Empty without remote access.
func MeshActive(moves []Move, env Pair) string {
	mesh := env.Mesh
	for _, m := range moves {
		if m.RemoteAt != nil && m.MovedBack == nil {
			mesh = m.To.Mesh
		}
	}
	return mesh
}

// MeshActiveNow is MeshActive over the cached moves.
func (s *Service) MeshActiveNow() (string, error) {
	moves, err := s.snapshot(context.Background())
	if err != nil {
		return "", err
	}
	return MeshActive(moves, s.d.Env), nil
}

// Failure is a device whose agent tried to move and could not.
type Failure struct {
	DeviceID uuid.UUID `json:"deviceId"`
	Name     string    `json:"name"`
	Error    string    `json:"error"`
	At       time.Time `json:"at"`
}

// MaxFailures bounds the list of failures.
const MaxFailures = 100

// Failures lists the devices whose agent reported, since the move began, that
// it could not move, and that have not reached the primary name since: the
// ones to look at before step 2, with the reason each agent gave.
func (s *Service) Failures(ctx context.Context, since time.Time, primary string) ([]Failure, error) {
	var out []Failure
	err := s.d.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT DISTINCT ON (a.device_id) a.device_id, d.name,
				coalesce(a.details->>'error', ''), a.occurred_at
			FROM audit_log a JOIN devices d ON d.id = a.device_id
			WHERE a.action IN ('device.address_change_failed', 'device.address_refuse') AND a.occurred_at >= $1
			  AND d.agent_uninstalled_at IS NULL AND d.agent_last_origin IS DISTINCT FROM $2
			ORDER BY a.device_id, a.occurred_at DESC`, since, primary)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var f Failure
			if err := rows.Scan(&f.DeviceID, &f.Name, &f.Error, &f.At); err != nil {
				return err
			}
			out = append(out, f)
			if len(out) >= MaxFailures {
				break
			}
		}
		return rows.Err()
	})
	return out, err
}

// MoveRemote is step 2 of the move in progress: MeshCentral moves to the
// move's remote access name. The server follows it within seconds (the app
// compares MeshActiveNow with what it serves). It needs step 1 (the move), the name on the
// console's site with a dot in it (MeshCentral's LAN-only rule), and at least
// MeshGap since MeshCentral's last move. MeshAgents follow through their
// EasyRMM agents at the next check-in.
func (s *Service) MoveRemote(ctx context.Context, actor audit.Actor) (Move, error) {
	var m Move
	err := s.d.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, moveLock); err != nil {
			return err
		}
		if s.held() {
			return ErrHeld
		}
		moves, err := list(ctx, tx)
		if err != nil {
			return err
		}
		idx := -1
		for i := len(moves) - 1; i >= 0; i-- {
			if moves[i].MovedBack == nil {
				idx = i
				break
			}
		}
		if idx < 0 {
			return ErrNoMove
		}
		m = moves[idx]
		switch {
		case m.RemovedAt != nil:
			return ErrFinished
		case m.To.Mesh == "":
			return ErrNoMesh
		case m.RemoteAt != nil:
			return ErrRemoteDone
		}
		if u, err := url.Parse(m.To.Mesh); err != nil || !strings.Contains(u.Hostname(), ".") ||
			!config.SameSite(hostOf(m.To.Console), u.Hostname()) {
			return ErrBadMesh
		}
		for _, o := range moves {
			if o.RemoteAt == nil {
				continue
			}
			if last := lastMeshChange(o); s.now().Sub(last) < MeshGap {
				return ErrTooSoon
			}
		}
		at := s.now()
		var by *uuid.UUID
		if actor.Type == audit.ActorUser {
			id := actor.ID
			by = &id
		}
		if _, err := tx.Exec(ctx, `UPDATE name_moves SET remote_moved_at = $2, remote_moved_by = $3 WHERE id = $1`, m.ID, at, by); err != nil {
			return err
		}
		m.RemoteAt = &at
		return s.record(ctx, tx, actor, "names.remote_moved", m)
	})
	if err == nil {
		s.forget()
	}
	return m, err
}

// RedirectFor says where a browser that asked for path at host should be sent
// (ADR-0061, step 4): the same path on the primary console name, when the move
// in progress has taken step 4 and host is one of the old console names. IP
// addresses are never redirected: they are the way in when DNS fails. The
// well-known paths (ACME's challenges, the passkeys' related origins) are
// answered where they are asked. Agent routes are not the console's and are
// dispatched before this.
func (s *Service) RedirectFor(host, path string) (target string, ok bool) {
	if strings.HasPrefix(path, "/.well-known/") {
		return "", false
	}
	moves, err := s.snapshot(context.Background())
	if err != nil {
		return "", false
	}
	return redirectTarget(moves, host, path)
}

func redirectTarget(moves []Move, host, path string) (string, bool) {
	open := -1
	for i := len(moves) - 1; i >= 0; i-- {
		if moves[i].MovedBack == nil {
			open = i
			break
		}
	}
	if open < 0 || moves[open].RedirectAt == nil { //nolint:gosec // open is checked above
		return "", false
	}
	h := strings.ToLower(host)
	if hh, _, err := net.SplitHostPort(h); err == nil {
		h = hh
	}
	if _, err := netip.ParseAddr(strings.Trim(h, "[]")); err == nil {
		return "", false
	}
	primary := moves[open].To.Console //nolint:gosec // open is checked above
	if hostOf(primary) == h {
		return "", false
	}
	for _, m := range moves {
		if m.MovedBack != nil {
			continue
		}
		if hostOf(m.From.Console) == h {
			if path == "" || path[0] != '/' {
				path = "/" + path
			}
			return primary + path, true
		}
	}
	return "", false
}

// ConsoleNames is what security keys follow (ADR-0061, slice 7): the primary
// console origin, every console origin the moves used (the primary first), and
// whether step 4 has the old names redirecting. From the cached moves; the
// pair .env names when they cannot be read.
func (s *Service) ConsoleNames() (primary string, origins []string, narrowed bool) {
	moves, err := s.snapshot(context.Background())
	if err != nil {
		return s.d.Env.Console, []string{s.d.Env.Console}, false
	}
	primary = s.d.Env.Console
	if p, ok := Primary(moves); ok {
		primary = p.Console
	}
	origins = []string{primary}
	for _, m := range moves {
		for _, o := range []string{m.From.Console, m.To.Console} {
			if o != "" && !slices.Contains(origins, o) {
				origins = append(origins, o)
			}
		}
		if m.MovedBack == nil && m.RedirectAt != nil {
			narrowed = true
		}
	}
	return primary, origins, narrowed
}

// Blocking says what step 4 of the move to `to` is waiting for.
func (s *Service) Blocking(ctx context.Context, to Pair) ([]string, error) {
	if s.d.Blockers == nil {
		return nil, nil
	}
	return s.d.Blockers(ctx, to)
}

// MoveRedirect is step 4 of the move in progress: the old console names send
// browsers to the new one. It waits for Deps.Blockers, which anyway overrides,
// and for nothing else; people sign in again at the new name, since sessions
// are per host. A move back ends it with the move.
func (s *Service) MoveRedirect(ctx context.Context, actor audit.Actor, anyway bool) (Move, error) {
	var m Move
	err := s.d.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock($1)`, moveLock); err != nil {
			return err
		}
		if s.held() {
			return ErrHeld
		}
		moves, err := list(ctx, tx)
		if err != nil {
			return err
		}
		idx := -1
		for i := len(moves) - 1; i >= 0; i-- {
			if moves[i].MovedBack == nil {
				idx = i
				break
			}
		}
		if idx < 0 {
			return ErrNoMove
		}
		m = moves[idx]
		if m.RemovedAt != nil {
			return ErrFinished
		}
		if m.RedirectAt != nil {
			return ErrRedirected
		}
		if !anyway && s.d.Blockers != nil {
			reasons, err := s.d.Blockers(ctx, m.To)
			if err != nil {
				return err
			}
			if len(reasons) > 0 {
				return &BlockedError{Reasons: reasons}
			}
		}
		at := s.now()
		var by *uuid.UUID
		if actor.Type == audit.ActorUser {
			id := actor.ID
			by = &id
		}
		if _, err := tx.Exec(ctx, `UPDATE name_moves SET redirect_at = $2, redirect_by = $3 WHERE id = $1`, m.ID, at, by); err != nil {
			return err
		}
		m.RedirectAt = &at
		return s.record(ctx, tx, actor, "names.redirect_started", m)
	})
	if err == nil {
		s.forget()
	}
	return m, err
}

// lastMeshChange is the later of a move's step 2 and its move back.
func lastMeshChange(m Move) time.Time {
	t := *m.RemoteAt
	if m.MovedBack != nil && m.MovedBack.After(t) {
		t = *m.MovedBack
	}
	return t
}

func hostOf(origin string) string {
	u, err := url.Parse(origin)
	if err != nil {
		return ""
	}
	return u.Hostname()
}

func (s *Service) record(ctx context.Context, tx pgx.Tx, actor audit.Actor, action string, m Move) error {
	if s.d.Audit == nil {
		return nil
	}
	return s.d.Audit.Write(ctx, tx, audit.Event{Actor: actor, Action: action, Outcome: audit.Success,
		TargetType: "name_move", TargetID: m.ID.String(),
		Details: map[string]any{"from": m.From.Console, "to": m.To.Console, "generation": m.Generation}})
}

// Describe is a move in a sentence, for logs.
func (m Move) Describe() string {
	return fmt.Sprintf("%s to %s", strings.TrimPrefix(m.From.Console, "https://"), strings.TrimPrefix(m.To.Console, "https://"))
}
