package namemoves

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Step 5: removing the old name (ADR-0061, slice 8). Once taken, the old
// names are no longer served and Move back is gone. It waits for the updater's
// rollback window and for every computer seen lately to have moved, and a
// super administrator can take it over that list ("Remove anyway").

// Waits of step 5.
const (
	// RollbackGrace is how long after the updater's rollback window closes
	// step 5 still waits: a rollback restores the database from before the
	// move.
	RollbackGrace = time.Hour
	// SeenWithin is how long ago a device must have been seen for its agent
	// on an old address to hold step 5.
	SeenWithin = 30 * 24 * time.Hour
	// statusFile is the updater's status in Deps.HoldDir.
	statusFile = "status.json"
)

// Pending says what step 5 waits for.
type Pending struct {
	// Reasons are sentences for the page.
	Reasons []string `json:"reasons"`
	// Devices are the computers still on an old name, at most MaxFailures.
	Devices []OldDevice `json:"devices"`
}

// OldDevice is a computer still on an old name.
type OldDevice struct {
	DeviceID uuid.UUID `json:"deviceId"`
	Name     string    `json:"name"`
	// What is on the old name: "easyrmm" for EasyRMM's agent, "easypatch" for
	// the EasyPatch agent, "meshagent" for its MeshAgent.
	Agent  string    `json:"agent"`
	SeenAt time.Time `json:"seenAt"`
}

// isIP reports whether a host is an IP address, which is never an old name:
// IP access is the way in when DNS fails.
func isIP(host string) bool {
	h := strings.Trim(host, "[]")
	if hh, _, err := net.SplitHostPort(host); err == nil {
		h = strings.Trim(hh, "[]")
	}
	_, err := netip.ParseAddr(h)
	return err == nil
}

// OldNames are the console origins, and the remote access origins, that the
// moves not moved back left behind and that are not the primary's: the names
// step 5 retires. IP addresses are never among them.
func OldNames(moves []Move, env Pair) (console, mesh []string) {
	primary := env
	if p, ok := Primary(moves); ok {
		primary = p
	}
	active := MeshActive(moves, env)
	add := func(list *[]string, o, not string) {
		if o == "" || o == not || hostOf(o) == hostOf(not) || isIP(hostOf(o)) {
			return
		}
		for _, x := range *list {
			if x == o {
				return
			}
		}
		*list = append(*list, o)
	}
	for _, m := range moves {
		if m.MovedBack != nil {
			continue
		}
		add(&console, m.From.Console, primary.Console)
		add(&mesh, m.From.Mesh, active)
	}
	return console, mesh
}

// OpenFrom is the console origin the move still in force came from, while that
// name is still served: from step 1 until step 5 or Move back. "" when there
// is none, and when the move began where the primary is.
func OpenFrom(moves []Move) string {
	i := openIndex(moves)
	if i < 0 || moves[i].RemovedAt != nil || moves[i].From.Console == moves[i].To.Console {
		return ""
	}
	return moves[i].From.Console
}

// RetiredFor says whether host is a name step 5 retired, and what the primary
// console is. The answer is the cached moves'.
func (s *Service) RetiredFor(host string) (primary string, ok bool) {
	moves, err := s.snapshot(context.Background())
	if err != nil {
		return "", false
	}
	return retiredFor(moves, s.d.Env, host)
}

func retiredFor(moves []Move, env Pair, host string) (string, bool) {
	h := strings.ToLower(host)
	if hh, _, err := net.SplitHostPort(h); err == nil {
		h = hh
	}
	if isIP(h) {
		return "", false
	}
	open := openIndex(moves)
	if open < 0 || moves[open].RemovedAt == nil {
		return "", false
	}
	console, mesh := OldNames(moves, env)
	primary := moves[open].To.Console
	for _, o := range append(console, mesh...) {
		if hostOf(o) == h {
			// A name that is the primary again (moved back across moves) is served.
			return primary, hostOf(primary) != h
		}
	}
	return "", false
}

func openIndex(moves []Move) int {
	for i := len(moves) - 1; i >= 0; i-- {
		if moves[i].MovedBack == nil {
			return i
		}
	}
	return -1
}

// rollbackUntil reads the end of the updater's rollback window from its status,
// when it offers one. It is read at the moment step 5 is asked about, never
// copied, so a rollback taken before it strands only the agents that had moved.
func (s *Service) rollbackUntil() (time.Time, bool) {
	if s.d.HoldDir == "" {
		return time.Time{}, false
	}
	f, err := os.Open(filepath.Join(s.d.HoldDir, statusFile)) //nolint:gosec // the updater's status directory, from the configuration
	if err != nil {
		return time.Time{}, false
	}
	defer func() { _ = f.Close() }()
	data, err := io.ReadAll(io.LimitReader(f, 1<<20))
	if err != nil {
		return time.Time{}, false
	}
	var st struct {
		Rollback *struct {
			Until time.Time `json:"until"`
		} `json:"rollback"`
	}
	if json.Unmarshal(data, &st) != nil || st.Rollback == nil || st.Rollback.Until.IsZero() {
		return time.Time{}, false
	}
	return st.Rollback.Until, true
}

// PendingRemoval lists what step 5 of the move in progress waits for.
func (s *Service) PendingRemoval(ctx context.Context) (Pending, error) {
	out := Pending{Reasons: []string{}, Devices: []OldDevice{}}
	moves, err := s.List(ctx)
	if err != nil {
		return out, err
	}
	if openIndex(moves) < 0 {
		return out, nil
	}
	return s.pending(ctx, moves)
}

func (s *Service) pending(ctx context.Context, moves []Move) (Pending, error) {
	out := Pending{Reasons: []string{}, Devices: []OldDevice{}}
	if until, ok := s.rollbackUntil(); ok && s.now().Before(until.Add(RollbackGrace)) {
		out.Reasons = append(out.Reasons, fmt.Sprintf("the updater can still roll back until %s, and step 5 waits an hour after that",
			until.UTC().Format("2006-01-02 15:04 MST")))
	}
	console, mesh := OldNames(moves, s.d.Env)
	if len(console) == 0 && len(mesh) == 0 {
		return out, nil
	}
	hosts := make([]string, 0, len(console))
	for _, o := range console {
		hosts = append(hosts, hostOf(o))
	}
	meshHosts := make([]string, 0, len(mesh))
	for _, o := range mesh {
		meshHosts = append(meshHosts, hostOf(o))
	}
	since := s.now().Add(-SeenWithin)
	waiting := 0
	err := s.d.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		// EasyRMM's agent last reached the server on an old name, and the
		// EasyPatch agent reports an old name as its server.
		rows, err := tx.Query(ctx, `
			SELECT d.id, d.name, 'easyrmm', d.agent_last_seen_at
			FROM devices d
			WHERE d.agent_public_key IS NOT NULL AND d.agent_uninstalled_at IS NULL AND d.agent_last_seen_at >= $1
			  AND split_part(split_part(coalesce(d.agent_last_origin, ''), '://', 2), ':', 1) = ANY($2)
			UNION ALL
			SELECT d.id, d.name, 'easypatch', d.agent_last_seen_at
			FROM devices d JOIN device_inventory i ON i.device_id = d.id
			WHERE d.agent_uninstalled_at IS NULL AND d.agent_last_seen_at >= $1
			  AND split_part(split_part(coalesce(i.data->'easyPatch'->>'serverUrl', ''), '://', 2), '/', 1) = ANY($2)
			UNION ALL
			SELECT d.id, d.name, 'meshagent', d.agent_last_seen_at
			FROM devices d
			WHERE d.agent_uninstalled_at IS NULL AND d.agent_last_seen_at >= $1
			  AND split_part(coalesce(d.agent_mesh_host, ''), ':', 1) = ANY($4)
			ORDER BY 2, 3 LIMIT $3`, since, hosts, MaxFailures, meshHosts)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var d OldDevice
			if err := rows.Scan(&d.DeviceID, &d.Name, &d.Agent, &d.SeenAt); err != nil {
				return err
			}
			out.Devices = append(out.Devices, d)
		}
		if err := rows.Err(); err != nil {
			return err
		}
		rows.Close()
		// Computers waiting for approval keep asking on the address they began
		// with, which serves enrollment until step 5; the request names no
		// address, so every one asking lately counts.
		return tx.QueryRow(ctx, `SELECT count(*) FROM enrollment_requests WHERE state = 'pending' AND last_seen_at >= $1`, since).Scan(&waiting)
	})
	if err != nil {
		return out, err
	}
	if waiting > 0 {
		out.Reasons = append(out.Reasons, fmt.Sprintf("%d computer%s waiting for approval %s asking on an old name", waiting, plural(waiting), isAre(waiting)))
	}
	if n := len(out.Devices); n > 0 {
		out.Reasons = append(out.Reasons, fmt.Sprintf("%d agent%s seen in the last 30 days %s still on an old name", n, plural(n), isAre(n)))
	}
	return out, nil
}

func plural(n int) string {
	if n == 1 {
		return ""
	}
	return "s"
}

func isAre(n int) string {
	if n == 1 {
		return "is"
	}
	return "are"
}

// RemoveOld is step 5 of the move in progress: the old names are no longer
// served, and the move is finished. It needs step 4 (the old name already
// sends browsers away) and waits for PendingRemoval, which anyway overrides.
func (s *Service) RemoveOld(ctx context.Context, actor audit.Actor, anyway bool) (Move, error) {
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
		idx := openIndex(moves)
		if idx < 0 {
			return ErrNoMove
		}
		m = moves[idx]
		switch {
		case m.RemovedAt != nil:
			return ErrFinished
		case m.RedirectAt == nil:
			return ErrNotYet
		}
		if !anyway {
			p, err := s.pending(ctx, moves)
			if err != nil {
				return err
			}
			if len(p.Reasons) > 0 {
				return &BlockedError{Reasons: p.Reasons}
			}
		}
		at := s.now()
		var by *uuid.UUID
		if actor.Type == audit.ActorUser {
			id := actor.ID
			by = &id
		}
		if _, err := tx.Exec(ctx, `UPDATE name_moves SET removed_at = $2, removed_by = $3, removed_anyway = $4 WHERE id = $1`, m.ID, at, by, anyway); err != nil {
			return err
		}
		m.RemovedAt = &at
		return s.record(ctx, tx, actor, "names.old_removed", m)
	})
	if err == nil {
		s.forget()
	}
	return m, err
}
