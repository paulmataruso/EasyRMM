package changes

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// What the host says of a change (its record's state), as modules pass it on.
const (
	HostArmed           = "armed"
	HostKept            = "kept"
	HostReverting       = "reverting"
	HostReverted        = "reverted"
	HostAlreadyReverted = "already_reverted"
	HostRevertFailed    = "revert_failed"
	// HostRefused is an apply the host turned down (revert_pending, revert_unavailable, probe_failed): nothing changed.
	HostRefused = "refused"
	// HostUnknown is a host with no record of the change.
	HostUnknown = "unknown"
)

// HostRecord is what a module read of the host's record of a change.
type HostRecord struct {
	// State is one of the Host constants.
	State string
	// Deadline is the host's deadline (UTC), when the record has one.
	Deadline *time.Time
	// Detail is the rest of the record, kept for the console (what failed, which files); never a secret.
	Detail json.RawMessage
}

// Settle puts the host's record into the change, in the transaction of the job's result (system scope). A module's
// native recorder calls it for the apply, keep, revert and status jobs. A change already closed stays as it is,
// except that a late word of the host overrides an unknown. An armed round-trip change is queued for its keep job.
func (s *Service) Settle(ctx context.Context, tx pgx.Tx, opID uuid.UUID, rec HostRecord) error {
	status, already := StatusUnknown, false
	switch rec.State {
	case HostArmed:
		status = StatusArmed
	case HostKept:
		status = StatusKept
	case HostReverting:
		status = StatusReverting
	case HostReverted:
		status = StatusReverted
	case HostAlreadyReverted:
		status, already = StatusReverted, true
	case HostRevertFailed:
		status = StatusRevertFailed
	case HostRefused:
		status = StatusRefused
	case HostUnknown:
	default:
		return apperr.Invalid("state", "The host reported a state the server does not know.")
	}
	detail := rec.Detail
	if len(detail) == 0 {
		detail = json.RawMessage(`{}`)
	}
	tag, err := tx.Exec(ctx, `UPDATE device_changes SET
			status = $2, host_state = $3, already_reverted = $4,
			host_deadline = coalesce($5, host_deadline),
			kept_at = CASE WHEN $2 = 'kept' THEN coalesce(kept_at, now()) ELSE kept_at END,
			kept_by = CASE WHEN $2 IN ('reverted', 'revert_failed', 'refused') THEN NULL ELSE kept_by END,
			closed_at = CASE WHEN $2 IN ('armed', 'reverting') THEN NULL ELSE coalesce(closed_at, now()) END,
			keep_due = ($2 = 'armed' AND kind = 'roundtrip' AND keep_job_id IS NULL)
		WHERE id = $1 AND status IN ('armed', 'reverting', 'unknown')`,
		opID, status, detail, already, rec.Deadline)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM device_changes WHERE id = $1`, opID).Scan(&n); err != nil {
			return err
		}
		if n == 0 {
			return jobs.RefusedResult("reported a change the server does not know")
		}
		return nil
	}
	if status == StatusArmed {
		select {
		case s.wake <- struct{}{}:
		default:
		}
	}
	return s.audit.Write(ctx, tx, audit.Event{
		Actor: audit.SystemActor("changes"), Action: "device.change.settle", Outcome: audit.Success,
		TargetType: "device_change", TargetID: opID.String(), Details: map[string]any{"state": rec.State},
	})
}

// SettledAfter is how long a closed change waits before the computer is told it may drop its record: the server has read the host's
// final word by then (a change closes only when its result, keep or deadline read has arrived).
const SettledAfter = 10 * time.Minute

// settledLimit bounds the list SettledIDs returns; older records go with the host's own seven days.
const settledLimit = 50

// SettledIDs names the changes of a computer the server has closed as kept, reverted, undone or refused (never a failed revert, which
// stays for a person to read), at least SettledAfter ago, newest first. A job that arms the next change sends the list, and the host drops
// its records of them (Windows: HKLM\SOFTWARE\EasyRMM\Change\Ops\<id>). It runs in the caller's transaction.
func SettledIDs(ctx context.Context, tx pgx.Tx, device uuid.UUID, now time.Time) ([]string, error) {
	rows, err := tx.Query(ctx, `SELECT id FROM device_changes
		WHERE device_id = $1 AND status IN ('kept', 'reverted', 'undone', 'refused') AND closed_at IS NOT NULL AND closed_at <= $2
		ORDER BY closed_at DESC LIMIT $3`, device, now.Add(-SettledAfter), settledLimit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []string{}
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out = append(out, id.String())
	}
	return out, rows.Err()
}

// MarkUndone records that a kept change was undone (the module's undo job succeeded).
func (s *Service) MarkUndone(ctx context.Context, tx pgx.Tx, opID uuid.UUID) error {
	_, err := tx.Exec(ctx, `UPDATE device_changes SET status = 'undone', closed_at = coalesce(closed_at, now()) WHERE id = $1 AND status = 'kept'`, opID)
	return err
}

// Keep asks the host to make a change permanent. A change that is closed
// already is returned as it is, with no job: a late keep of one the host put
// back answers with that outcome (reverted, already_reverted).
func (s *Service) Keep(ctx context.Context, c access.Caller, device, opID uuid.UUID) (*Change, *jobs.Job, error) {
	return s.send(ctx, c, device, opID, "keep")
}

// Revert asks the host to put a change back now. Callers ask for a second
// factor first (tier 2).
func (s *Service) Revert(ctx context.Context, c access.Caller, device, opID uuid.UUID) (*Change, *jobs.Job, error) {
	return s.send(ctx, c, device, opID, "revert")
}

func (s *Service) send(ctx context.Context, c access.Caller, device, opID uuid.UUID, verb string) (*Change, *jobs.Job, error) {
	ch, err := s.Get(ctx, c, device, opID)
	if err != nil {
		return nil, nil, err
	}
	m, ok := s.module(ch.Module)
	if !ok || ch.Status == StatusPreviewed {
		return nil, nil, apperr.NotFound()
	}
	if err := c.Require(m.Perm, rbac.Site(ch.OrganizationID, ch.SiteID)); err != nil {
		return nil, nil, err
	}
	if !ch.Open {
		return ch, nil, nil
	}
	job, err := s.start(ctx, c, ch, m, verb)
	if err != nil {
		return nil, nil, err
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if verb == "keep" {
			_, err := tx.Exec(ctx, `UPDATE device_changes SET keep_job_id = $2, kept_by = $3 WHERE id = $1 AND status IN ('armed', 'reverting')`,
				opID, job.ID, actorID(c))
			if err != nil {
				return err
			}
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: c.Actor, Action: "device.change." + verb, Outcome: audit.Success,
			OrganizationID: ch.OrganizationID, SiteID: ch.SiteID, DeviceID: device,
			TargetType: "device_change", TargetID: opID.String(), Details: map[string]any{"module": ch.Module, "jobId": job.ID},
		})
	})
	if err != nil {
		return nil, nil, err
	}
	ch, err = s.Get(ctx, c, device, opID)
	return ch, job, err
}

// start creates the module's keep, revert or status job for a change.
func (s *Service) start(ctx context.Context, c access.Caller, ch *Change, m Module, verb string) (*jobs.Job, error) {
	build := map[string]func(Change) jobs.NativeJob{"keep": m.Keep, "revert": m.Revert, "status": m.Status}[verb]
	if build == nil {
		return nil, errors.New("changes: module " + m.Name + " has no " + verb)
	}
	in := build(*ch)
	// These jobs are never gated: they are how a change ends.
	in.Action, in.Change = "", nil
	in.ChangeControl = true // and no Hyper-V hold keeps them back
	return s.jobs.CreateNativeJob(ctx, c, ch.DeviceID, in)
}

// Run sends the keep jobs of round-trip changes and reads the host's record of
// changes past their deadline, until ctx ends.
func (s *Service) Run(ctx context.Context) {
	t := time.NewTicker(tick)
	defer t.Stop()
	for {
		s.Process(ctx)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		case <-s.wake:
		}
	}
}

// Process does one pass of Run.
func (s *Service) Process(ctx context.Context) {
	sys := access.System("changes")
	s.expire(ctx, sys)
	for _, due := range []struct {
		verb, where, set string
	}{
		{"keep", `status = 'armed' AND keep_due AND keep_job_id IS NULL`, `keep_due = false`},
		{"status", `status IN ('armed', 'reverting') AND next_check_at <= now()`, `next_check_at = now() + make_interval(secs => $2)`},
	} {
		list, err := s.due(ctx, due.where)
		if err != nil {
			s.log.Warn("changes: listing due changes failed", "error", err)
			continue
		}
		for _, ch := range list {
			s.processOne(ctx, sys, ch, due.verb, due.set)
		}
	}
}

func (s *Service) due(ctx context.Context, where string) ([]Change, error) {
	var out []Change
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+columns+` FROM device_changes c WHERE `+where+` ORDER BY c.created_at LIMIT 100`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			ch, err := scan(rows)
			if err != nil {
				return err
			}
			out = append(out, *ch)
		}
		return rows.Err()
	})
	return out, err
}

func (s *Service) processOne(ctx context.Context, sysCaller access.Caller, ch Change, verb, set string) {
	m, ok := s.module(ch.Module)
	if !ok {
		return
	}
	// The next read is set first, so a failure does not make a loop of retries.
	secs := int(retry.Seconds())
	if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if verb == "keep" {
			_, err := tx.Exec(ctx, `UPDATE device_changes SET next_check_at = now() + make_interval(secs => $2) WHERE id = $1`, ch.ID, secs)
			return err
		}
		_, err := tx.Exec(ctx, `UPDATE device_changes SET `+set+` WHERE id = $1`, ch.ID, secs)
		return err
	}); err != nil {
		s.log.Warn("changes: scheduling a read failed", "change", ch.ID, "error", err)
		return
	}
	job, err := s.start(ctx, sysCaller, &ch, m, verb)
	if err != nil {
		s.log.Warn("changes: sending a job failed", "change", ch.ID, "verb", verb, "error", err)
		return
	}
	if verb != "keep" {
		return
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE device_changes SET keep_job_id = $2, keep_due = false WHERE id = $1`, ch.ID, job.ID); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: sysCaller.Actor, Action: "device.change.keep", Outcome: audit.Success,
			OrganizationID: ch.OrganizationID, SiteID: ch.SiteID, DeviceID: ch.DeviceID,
			TargetType: "device_change", TargetID: ch.ID.String(), Details: map[string]any{"module": ch.Module, "jobId": job.ID, "automatic": true},
		})
	})
	if err != nil {
		s.log.Warn("changes: recording a keep job failed", "change", ch.ID, "error", err)
	}
}

// AgentReturned is called when a computer's agent checks in after it was away. A change of that computer that is past its
// deadline is read at once, not at the next timer read (up to five minutes away), so that its record settles on this check-in.
// A change that is not past its deadline is left alone: the host puts it back, or the person keeps it, at the deadline.
func (s *Service) AgentReturned(ctx context.Context, device uuid.UUID) {
	// One early read per computer in each retry period: a computer that answers slowly is not read at every check-in.
	s.returnedMu.Lock()
	if last, ok := s.returnedAt[device]; ok && s.now().Sub(last) < retry {
		s.returnedMu.Unlock()
		return
	}
	s.returnedMu.Unlock()
	var due bool
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE device_changes SET next_check_at = now()
			WHERE device_id = $1 AND status IN ('armed', 'reverting')
				AND coalesce(host_deadline, armed_at + make_interval(secs => window_seconds)) < now()
				AND coalesce(next_check_at, now()) > now()`, device)
		due = err == nil && tag.RowsAffected() > 0
		return err
	})
	if err != nil {
		s.log.Warn("changes: a returned agent's overdue change was not queued for a read", "device", device, "error", err)
		return
	}
	if due {
		s.returnedMu.Lock()
		if s.returnedAt == nil {
			s.returnedAt = map[uuid.UUID]time.Time{}
		}
		s.returnedAt[device] = s.now()
		s.returnedMu.Unlock()
		select {
		case s.wake <- struct{}{}:
		default:
		}
	}
}

// expire closes the open changes that are long past their deadline and still have no word from the host (a status read that never
// landed: the computer was off, or the job failed). The change becomes unknown, so it no longer blocks the computer, and one more
// status read is sent; if the host answers, Settle puts its word over the unknown. It heals records stuck by an older server too.
func (s *Service) expire(ctx context.Context, sysCaller access.Caller) {
	var closed []Change
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `UPDATE device_changes c SET status = 'unknown', closed_at = now(), keep_due = false,
				host_state = '{"code":"no_answer","reason":"The computer did not answer in time, so the server does not know if this change was kept or put back."}'
			WHERE c.status IN ('armed', 'reverting')
				AND coalesce(c.host_deadline, c.armed_at + make_interval(secs => c.window_seconds)) + make_interval(secs => $1) < now()
			RETURNING `+columns, int(ExpireAfter.Seconds()))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			ch, err := scan(rows)
			if err != nil {
				return err
			}
			closed = append(closed, *ch)
		}
		if err := rows.Err(); err != nil {
			return err
		}
		rows.Close()
		for _, ch := range closed {
			if err := s.audit.Write(ctx, tx, audit.Event{
				Actor: audit.SystemActor("changes"), Action: "device.change.expire", Outcome: audit.Success,
				TargetType: "device_change", TargetID: ch.ID.String(), Details: map[string]any{"state": StatusUnknown},
			}); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		s.log.Warn("changes: closing overdue changes failed", "error", err)
		return
	}
	for i := range closed {
		if m, ok := s.module(closed[i].Module); ok {
			if _, err := s.start(ctx, sysCaller, &closed[i], m, "status"); err != nil {
				s.log.Warn("changes: the last read of an overdue change was not sent", "change", closed[i].ID, "error", err)
			}
		}
	}
}
