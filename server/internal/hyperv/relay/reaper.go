package relay

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// watchEvery is how often an open session is checked against the rules that can end it (a variable so a test can shorten it).
var watchEvery = 5 * time.Second

// reapEvery is how often the reaper runs.
var reapEvery = 10 * time.Second

// watch ends a session when a rule says so: idle too long, past its longest time, its web session revoked or its user
// disabled, its VM gone or stopped. It runs every 5 seconds for the life of the session.
func (s *Service) watch(l *live) {
	t := time.NewTicker(watchEvery)
	defer t.Stop()
	for {
		select {
		case <-l.ctx.Done():
			return
		case <-t.C:
		case <-l.poke:
		}
		if reason := s.verdict(l); reason != "" {
			s.end(l, reason)
			return
		}
	}
}

// verdict is the reason to end a session now, or "".
func (s *Service) verdict(l *live) string {
	ctx, cancel := context.WithTimeout(l.ctx, 10*time.Second)
	defer cancel()
	t := s.timings(ctx)
	now := s.now()
	switch {
	case now.Sub(time.Unix(0, l.activity.Load())) >= t.idle:
		return hvaccess.CloseIdle
	case now.Sub(time.Unix(0, l.created.Load())) >= t.max:
		return hvaccess.CloseHardTimeout
	}
	var status string
	var revoked bool
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT u.status, (s.revoked_at IS NOT NULL OR s.expires_at <= now()) FROM users u
			LEFT JOIN sessions s ON s.id = $2 AND s.user_id = u.id WHERE u.id = $1`, l.sess.OperatorID, l.webSession).Scan(&status, &revoked)
	})
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		return hvaccess.CloseUserDisabled
	case err != nil:
		return "" // a read that failed ends nothing; the next one decides
	case status != "active":
		return hvaccess.CloseUserDisabled
	case revoked:
		return hvaccess.CloseSessionRevoked
	}
	v, err := s.inventoryVM(ctx, l.sess.DeviceID, l.sess.VMID)
	switch {
	case apperrNotFound(err):
		return hvaccess.CloseVMMoved
	case err != nil:
		return ""
	}
	if _, ok := stateRefusal(v.state); !ok {
		return hvaccess.CloseVMStopped
	}
	return ""
}

// Run is the reaper: on start it closes every session the last run left open, then every few seconds it closes a pending
// session older than 30 seconds, an open row with no session behind it, and once a day purges old rows.
func (s *Service) Run(ctx context.Context) {
	if _, err := s.reapOrphans(ctx, true); err != nil && ctx.Err() == nil {
		s.log.Error("hyperv relay: closing the sessions of the last run failed", "error", err)
	}
	t := time.NewTicker(reapEvery)
	defer t.Stop()
	purged := time.Time{}
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		if _, err := s.reapOrphans(ctx, false); err != nil && ctx.Err() == nil {
			s.log.Error("hyperv relay: the reaper failed", "error", err)
		}
		if s.now().Sub(purged) > 24*time.Hour {
			if _, err := s.PurgeClosed(ctx); err == nil {
				purged = s.now()
			}
		}
	}
}

// reapOrphans closes rows that have no session in memory: at start, every open or pending row (server_restarted); later,
// a pending row older than 30 seconds (setup_timeout) and an open row whose agent has not answered for a minute and a half
// (agent_lost). Sessions held in memory are not touched here: they end by their own rules, except a pending one that never
// got its stream, which is ended through its own end so its ends are closed too.
func (s *Service) reapOrphans(ctx context.Context, start bool) (int, error) {
	type row struct {
		id     uuid.UUID
		reason string
	}
	var rows []row
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		// A pending browser row is reaped 30 seconds after it was made. A pending native row waits for its file to be used: until
		// the token's expiry plus a grace, with the reason not_connected (the temporary account, if any, goes with the session).
		q := `SELECT id, CASE WHEN $1 THEN 'server_restarted' WHEN state = 'pending' THEN CASE WHEN front = 'native' THEN 'not_connected' ELSE 'setup_timeout' END ELSE 'agent_lost' END
			FROM hyperv_relay_sessions WHERE state <> 'closed' AND ($1
			OR (state = 'pending' AND front = 'browser' AND created_at < now() - make_interval(secs => $2))
			OR (state = 'pending' AND front = 'native' AND coalesce(gateway_expires_at, created_at) < now() - make_interval(secs => $4))
			OR (state = 'open' AND coalesce(last_ping_at, opened_at) < now() - make_interval(secs => $3)))`
		rs, err := tx.Query(ctx, q, start, hvaccess.LimitPendingReapSeconds, 9*hvaccess.LimitPingSeconds, hvaccess.NativeLimitPendingReapGraceSeconds)
		if err != nil {
			return err
		}
		defer rs.Close()
		for rs.Next() {
			var r row
			if err := rs.Scan(&r.id, &r.reason); err != nil {
				return err
			}
			rows = append(rows, r)
		}
		return rs.Err()
	})
	if err != nil {
		return 0, err
	}
	for _, r := range rows {
		s.endByID(ctx, r.id, r.reason)
	}
	return len(rows), nil
}

// RelayOpenResult is the host's answer to relay_open when the job finished without the agent having dialed in: a refusal
// code (target_not_vm_address, no_host_path, vm_not_running, shielded_vm, agent_too_old and so on) ends the session at
// once with that code, so the viewer shows why. A success changes nothing: the agent's stream is the proof.
func (s *Service) RelayOpenResult(ctx context.Context, session uuid.UUID, ok bool, code string) {
	if ok || code == "" {
		return
	}
	if _, known := hvaccess.Refusals[code]; !known && code != "shielded_vm" && code != "vm_busy" {
		code = hvaccess.CloseAgentStreamClosed
	}
	s.endByID(ctx, session, code)
}
