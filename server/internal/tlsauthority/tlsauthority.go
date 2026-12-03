// Package tlsauthority replaces EasyRMM's own certificate authority after a
// leak, from the console (ADR-0057, "Amended 2026-12-03"). The replacement has
// three steps. Begin makes a new authority beside the old one, which is still
// served, and asks every agent, through the signed trust instruction of
// ADR-0055, to verify a certificate of the new one and add it to what it
// trusts. Switch serves the new authority once no recently seen agent trusts
// the old one alone, and takes effect when the server restarts. Finish deletes
// the old authority's key. Until Finish, Rollback undoes the replacement.
// Every step is audited, safe to repeat, and refused when the state does not
// allow it.
package tlsauthority

import (
	"context"
	"errors"
	"log/slog"
	"slices"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/pki"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/tlsmove"
	"github.com/paulmataruso/easyrmm/server/internal/tlstrust"
)

// Errors of a replacement.
var (
	ErrUnavailable = apperr.Conflict("authority_unavailable", "This server does not use its own certificate authority.")
	ErrPending     = apperr.Conflict("authority_pending", "A replacement of the authority is already under way. Finish it or roll it back first.")
	ErrNone        = apperr.Conflict("authority_none", "No replacement of the authority is under way.")
	ErrNotSwitched = apperr.Conflict("authority_not_switched", "The new authority is not served yet. Switch to it first.")
	ErrSwitched    = apperr.Conflict("authority_switched", "The new authority is already served.")
)

// errBehind is the code of the refusal that carries the counts of the agents that stand in the way.
const errBehind = "authority_agents_behind"

// Asker is the agent trust service.
type Asker interface {
	Ask(ctx context.Context, devices []uuid.UUID, t tlstrust.Target, force bool) error
}

// Deps are what the service uses.
type Deps struct {
	DB     *database.DB
	Audit  *audit.Logger
	Sealer *secrets.Sealer
	// Served is the authority the server runs with; nil when the server does
	// not use its own authority.
	Served *pki.Authority
	Trust  Asker
	// Hosts are the host names and addresses agents reach the server by.
	Hosts func() []string
	// Restart makes the server start again, so that it serves what the
	// database now holds. Nil restarts nothing.
	Restart func()
	Log     *slog.Logger
	Now     func() time.Time
}

// Service replaces the authority.
type Service struct{ d Deps }

// New builds the service.
func New(d Deps) *Service {
	if d.Now == nil {
		d.Now = time.Now
	}
	if d.Log == nil {
		d.Log = slog.New(slog.DiscardHandler)
	}
	return &Service{d: d}
}

// Counts are the agents seen in the last 30 days, by the authorities they
// report (ADR-0057, What agents report).
type Counts struct {
	// OldOnly trust the old authority and not the new one.
	OldOnly int
	// Both trust both.
	Both int
	// NewOnly trust the new authority and not the old one.
	NewOnly int
	// NotReporting have not reported their authorities: an older build, or not
	// connected since. They count as trusting the old one alone.
	NotReporting int
	// Other trust an authority that is neither (or the system's roots alone).
	Other int
}

// Behind is how many agents stand in the way of the switch.
func (c Counts) Behind() int { return c.OldOnly + c.NotReporting + c.Other }

// Status is the replacement's state.
type Status struct {
	Phase   pki.Phase
	BeganAt time.Time
	// Old and New are the fingerprints (lowercase hex SHA-256) of the old and
	// the new authority; empty when there is no replacement.
	Old, New string
	Agents   Counts
	// Total is the agents counted.
	Total int
	// RestartPending is true after a switch or rollback until the server
	// serves the authority the database holds.
	RestartPending bool
}

func (s *Service) enabled() error {
	if s.d.Served == nil {
		return ErrUnavailable
	}
	return nil
}

func (s *Service) event(by audit.Actor, action string, details map[string]any) audit.Event {
	return audit.Event{Actor: by, Action: action, Outcome: audit.Success, TargetType: "tls_authority", Details: details}
}

// Status reads the replacement and counts the agents.
func (s *Service) Status(ctx context.Context) (Status, error) {
	if err := s.enabled(); err != nil {
		return Status{}, err
	}
	var in pki.Info
	if err := s.d.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) (err error) {
		in, err = pki.Inspect(ctx, tx, s.d.Sealer)
		return
	}); err != nil {
		return Status{}, err
	}
	st := Status{Phase: in.Phase, BeganAt: in.BeganAt}
	// The server in memory serves what it loaded at start.
	st.RestartPending = in.Served != pki.FingerprintHex(s.d.Served.DER())
	switch in.Phase {
	case pki.PhaseBoth:
		st.Old, st.New = in.Served, in.Pending
	case pki.PhaseSwitched:
		st.Old, st.New = in.Retired, in.Served
	default:
		return st, nil
	}
	var err error
	st.Agents, st.Total, err = s.count(ctx, st.Old, st.New)
	return st, err
}

type seenDevice struct {
	id     uuid.UUID
	org    uuid.UUID
	auth   []string
	hasRep bool
}

// seen lists the enrolled devices seen in the last 30 days.
func (s *Service) seen(ctx context.Context) ([]seenDevice, error) {
	var out []seenDevice
	err := s.d.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id, organization_id, agent_authorities FROM devices
			WHERE agent_public_key IS NOT NULL AND agent_last_seen_at > $1 ORDER BY id`, s.d.Now().Add(-tlsmove.SeenWithin))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var d seenDevice
			var auth []string
			if err := rows.Scan(&d.id, &d.org, &auth); err != nil {
				return err
			}
			d.auth, d.hasRep = auth, auth != nil
			out = append(out, d)
		}
		return rows.Err()
	})
	return out, err
}

func (s *Service) count(ctx context.Context, oldFP, newFP string) (Counts, int, error) {
	devs, err := s.seen(ctx)
	if err != nil {
		return Counts{}, 0, err
	}
	var c Counts
	for _, d := range devs {
		hasOld, hasNew := slices.Contains(d.auth, oldFP), slices.Contains(d.auth, newFP)
		switch {
		case !d.hasRep:
			c.NotReporting++
		case hasOld && hasNew:
			c.Both++
		case hasOld:
			c.OldOnly++
		case hasNew:
			c.NewOnly++
		default:
			c.Other++
		}
	}
	return c, len(devs), nil
}

// Begin makes the new authority and asks the agents to learn it.
func (s *Service) Begin(ctx context.Context, by audit.Actor) (Status, error) {
	if err := s.enabled(); err != nil {
		return Status{}, err
	}
	err := s.d.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		in, err := pki.Begin(ctx, tx, s.d.Sealer, s.d.Now())
		if errors.Is(err, pki.ErrReplacementPending) {
			return ErrPending
		}
		if err != nil {
			return err
		}
		return s.d.Audit.Write(ctx, tx, s.event(by, "tls.authority_begin", map[string]any{"old": in.Served, "new": in.Pending}))
	})
	if err != nil {
		return Status{}, err
	}
	askErr := s.Resend(ctx)
	st, err := s.Status(ctx)
	if err != nil {
		return st, err
	}
	return st, askErr
}

// Resend asks the agents again, for those enrolled or back online since. It
// changes nothing else and is safe to repeat.
func (s *Service) Resend(ctx context.Context) error {
	if err := s.enabled(); err != nil {
		return err
	}
	var pending *pki.Authority
	if err := s.d.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) (err error) {
		pending, err = pki.Pending(ctx, tx, s.d.Sealer)
		return
	}); err != nil {
		if errors.Is(err, pki.ErrNoReplacement) {
			return ErrNone
		}
		return err
	}
	names, ips := s.d.Served.Addresses()
	if err := pending.SetAddresses(ctx, names, ips); err != nil {
		return err
	}
	leaf, err := pending.Certificate()
	if err != nil {
		return err
	}
	devs, err := s.seen(ctx)
	if err != nil {
		return err
	}
	var ids []uuid.UUID
	for _, d := range devs {
		if devscope.Allowed(d.org) {
			ids = append(ids, d.id)
		}
	}
	if len(ids) == 0 || s.d.Trust == nil {
		return nil
	}
	chain := tlstrust.Chain{Purpose: agentproto.TrustTarget, DER: leaf.Certificate}
	for _, host := range s.d.Hosts() {
		t := tlstrust.Target{Origin: host, Chains: []tlstrust.Chain{chain}, AddCerts: [][]byte{pending.DER()}}
		if err := s.d.Trust.Ask(ctx, ids, t, false); err != nil {
			return err
		}
	}
	return nil
}

// Switch serves the new authority from the next start. It is refused while a
// recently seen agent trusts the old authority alone, unless strand is true;
// those agents are then cut off and have to be installed again.
func (s *Service) Switch(ctx context.Context, by audit.Actor, strand bool) (Status, error) {
	st, err := s.Status(ctx)
	if err != nil {
		return st, err
	}
	switch st.Phase {
	case pki.PhaseNone:
		return st, ErrNone
	case pki.PhaseSwitched:
		return st, ErrSwitched
	}
	if n := st.Agents.Behind(); n > 0 && !strand {
		return st, apperr.ConflictCounts(errBehind, "Some agents do not trust the new authority yet. They would lose contact with the server.",
			map[string]int{"oldOnly": st.Agents.OldOnly, "notReporting": st.Agents.NotReporting, "other": st.Agents.Other})
	}
	err = s.d.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		in, err := pki.Switch(ctx, tx, s.d.Sealer, s.d.Now())
		if errors.Is(err, pki.ErrAlreadySwitched) {
			return ErrSwitched
		}
		if errors.Is(err, pki.ErrNoReplacement) {
			return ErrNone
		}
		if err != nil {
			return err
		}
		return s.d.Audit.Write(ctx, tx, s.event(by, "tls.authority_switch", map[string]any{
			"old": in.Retired, "new": in.Served, "stranded": st.Agents.Behind(), "strand": strand}))
	})
	if err != nil {
		return st, err
	}
	s.restart()
	return s.Status(ctx)
}

// Rollback undoes a replacement that is not finished.
func (s *Service) Rollback(ctx context.Context, by audit.Actor) (Status, error) {
	if err := s.enabled(); err != nil {
		return Status{}, err
	}
	var after pki.Phase
	err := s.d.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		before, err := pki.Inspect(ctx, tx, s.d.Sealer)
		if err != nil {
			return err
		}
		in, err := pki.Rollback(ctx, tx, s.d.Sealer, s.d.Now())
		if errors.Is(err, pki.ErrNoReplacement) {
			return ErrNone
		}
		if err != nil {
			return err
		}
		after = before.Phase
		return s.d.Audit.Write(ctx, tx, s.event(by, "tls.authority_rollback", map[string]any{"from": string(before.Phase), "served": in.Served}))
	})
	if err != nil {
		return Status{}, err
	}
	if after == pki.PhaseSwitched {
		s.restart()
	}
	return s.Status(ctx)
}

// Finish deletes the old authority's key once the new one is served and the
// server has restarted with it.
func (s *Service) Finish(ctx context.Context, by audit.Actor) (Status, error) {
	st, err := s.Status(ctx)
	if err != nil {
		return st, err
	}
	switch st.Phase {
	case pki.PhaseNone:
		return st, ErrNone
	case pki.PhaseBoth:
		return st, ErrNotSwitched
	}
	if st.RestartPending {
		return st, apperr.Conflict("authority_restart_pending", "The server has not restarted with the new authority yet. Wait for it, then finish.")
	}
	err = s.d.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		in, err := pki.Finish(ctx, tx, s.d.Sealer)
		if errors.Is(err, pki.ErrNoReplacement) {
			return ErrNone
		}
		if err != nil {
			return err
		}
		return s.d.Audit.Write(ctx, tx, s.event(by, "tls.authority_finish", map[string]any{"deleted": in.Retired, "served": in.Served}))
	})
	if err != nil {
		return st, err
	}
	return s.Status(ctx)
}

func (s *Service) restart() {
	if s.d.Restart != nil {
		s.d.Restart()
	}
}
