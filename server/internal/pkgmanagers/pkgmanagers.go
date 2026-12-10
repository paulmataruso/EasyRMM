// Package pkgmanagers keeps winget and Chocolatey on every Windows computer
// (ADR-0107). The EasyRMM agent's install does not install them: a slow or
// failed download would stall or fail the agent. Instead the server's sweep
// notices a Windows computer whose inventory does not show both working and
// has it run the "ensure package managers" step (jobs.EnsurePackageManagers),
// a script that installs what is missing, verifies both and leaves a report
// that the agent reads into the inventory. A failure there is shown on the
// device page; it never touches the agent.
package pkgmanagers

import (
	"context"
	"log/slog"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Ensurer starts the step on one computer.
type Ensurer interface {
	EnsurePackageManagers(ctx context.Context, c access.Caller, device uuid.UUID, trigger string) error
}

// Timing of the sweep.
const (
	// perSweep bounds how many computers one sweep starts the step on, so a
	// fleet is brought up over some minutes, not at once.
	perSweep = 25
	// verifyEvery is how often the step runs where both managers work: the
	// report the agent reads is renewed.
	verifyEvery = 7 * 24 * time.Hour
	// retryBase is the wait before the step is run again where a manager does
	// not work; it doubles with each failed run up to retryMax.
	retryBase = 6 * time.Hour
	retryMax  = 72 * time.Hour
)

// sweepEvery and firstSweep are variables so that a test can shorten them.
var (
	sweepEvery = 5 * time.Minute
	firstSweep = 45 * time.Second
)

// lockSweep is the advisory lock of the server that runs the sweep.
const lockSweep int64 = 0x4552_4d4d_504d_4752 // "ERMMPMGR"

// Service runs the sweep.
type Service struct {
	db  *database.DB
	run Ensurer
	log *slog.Logger
	now func() time.Time
}

// New builds the service.
func New(db *database.DB, run Ensurer, log *slog.Logger) *Service {
	if log == nil {
		log = slog.Default()
	}
	return &Service{db: db, run: run, log: log, now: time.Now}
}

// State is what the sweep knows of one computer.
type State struct {
	// Reported says the agent sent the package managers' state.
	Reported bool
	// AllOK says both winget and Chocolatey were verified working.
	AllOK bool
	// Attempted is when the step was last started; zero when never.
	Attempted time.Time
	// Attempts is how many runs in a row ended without both working.
	Attempts int
}

// Due says whether the step should be started on a computer now. A computer
// that never had it is due at once. Where both managers work it is renewed
// weekly; where one does not, it is tried again after 6 hours, then 12, 24, up
// to 72, so a computer without internet access is not asked all day. An agent
// that does not report the state (an old one) is asked weekly, which is
// harmless: the step changes nothing that works.
func Due(st State, now time.Time) bool {
	if st.Attempted.IsZero() {
		return true
	}
	age := now.Sub(st.Attempted)
	switch {
	case st.Reported && st.AllOK, !st.Reported:
		return age >= verifyEvery
	}
	wait := retryBase
	for i := 1; i < st.Attempts && wait < retryMax; i++ {
		wait *= 2
	}
	return age >= min(wait, retryMax)
}

// Run is the sweep: one server at a time (an advisory lock).
func (s *Service) Run(ctx context.Context) {
	lead := s.db.Leader(lockSweep)
	defer lead.Close()
	wait := firstSweep
	for {
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
		wait = sweepEvery
		if ok, err := lead.Lead(ctx); err != nil || !ok {
			continue
		}
		if err := s.Sweep(ctx); err != nil && ctx.Err() == nil {
			s.log.Warn("package managers: the sweep failed", "error", err)
		}
	}
}

type candidate struct {
	id uuid.UUID
	State
}

// candidates lists the Windows computers that are online and have sent their
// inventory (so they are enrolled and their agent is up), with what the sweep
// knows of each.
func (s *Service) candidates(ctx context.Context) ([]candidate, error) {
	var out []candidate
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT d.id, i.data->'packageManagers' IS NOT NULL,
				coalesce((i.data#>>'{packageManagers,winget,ok}')::boolean AND (i.data#>>'{packageManagers,choco,ok}')::boolean, false),
				a.attempted_at, coalesce(a.attempts, 0)
			FROM devices d
			JOIN device_inventory i ON i.device_id = d.id
			LEFT JOIN device_package_manager_attempts a ON a.device_id = d.id
			WHERE d.platform = 'windows' AND d.agent_public_key IS NOT NULL AND d.replaced_at IS NULL
			AND coalesce(d.agent_online_until > now(), false)
			ORDER BY a.attempted_at NULLS FIRST, d.id`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var c candidate
			var at *time.Time
			if err := rows.Scan(&c.id, &c.Reported, &c.AllOK, &at, &c.Attempts); err != nil {
				return err
			}
			if at != nil {
				c.Attempted = *at
			}
			out = append(out, c)
		}
		return rows.Err()
	})
	return out, err
}

// Sweep starts the step on the computers that are due, at most perSweep.
func (s *Service) Sweep(ctx context.Context) error {
	cs, err := s.candidates(ctx)
	if err != nil {
		return err
	}
	sys := access.System("package managers")
	started := 0
	for _, c := range cs {
		if started >= perSweep {
			break
		}
		if c.Reported && c.AllOK && c.Attempted.IsZero() {
			// Both work already, as its agent says: nothing to start. The
			// weekly renewal counts from now.
			if err := s.record(ctx, c.id, s.now(), 0); err != nil {
				return err
			}
			continue
		}
		if c.Reported && c.AllOK && c.Attempts > 0 {
			// Working again: the count starts over.
			if err := s.record(ctx, c.id, c.Attempted, 0); err != nil {
				return err
			}
			c.Attempts = 0
		}
		if !Due(c.State, s.now()) {
			continue
		}
		if err := s.run.EnsurePackageManagers(ctx, sys, c.id, "automatic"); err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			// The computer cannot take the step now (an old agent, a change in
			// progress): it is asked again at the next due time.
			s.log.Info("package managers: the step was not started", "device", c.id, "reason", err.Error())
		} else {
			started++
		}
		next := c.Attempts + 1
		if c.Reported && c.AllOK {
			next = 1
		}
		if err := s.record(ctx, c.id, s.now(), next); err != nil {
			return err
		}
	}
	return nil
}

// Repair is a person's Repair button: it starts the step on one computer at
// once, whatever the sweep's schedule says. The caller needs software.manage
// there; the job is the caller's and is audited as such.
func (s *Service) Repair(ctx context.Context, c access.Caller, device uuid.UUID) error {
	if err := s.run.EnsurePackageManagers(ctx, c, device, "repair"); err != nil {
		return err
	}
	// The next sweep waits from now.
	return s.record(ctx, device, s.now(), 1)
}

func (s *Service) record(ctx context.Context, device uuid.UUID, at time.Time, attempts int) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO device_package_manager_attempts (device_id, attempted_at, attempts) VALUES ($1, $2, $3)
			ON CONFLICT (device_id) DO UPDATE SET attempted_at = excluded.attempted_at, attempts = excluded.attempts`, device, at, attempts)
		return err
	})
}
