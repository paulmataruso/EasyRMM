package cabackups

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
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

// Restore in place (ADR-0103 section 5.4, the restore's steps): the server starts the CA module's restore action with the
// backup's parts as inputs, and then follows the restore task on the computer by reading its journal (restore_status) until
// it ends. The computer does the work in a task that survives the agent and a restart; this side only starts it, tells it
// which revocations EasyRMM itself made since the backup (so that they come back even when the live database cannot be
// read), and keeps the record.

// restorePollEvery is how often the journal of a running restore is read.
const restorePollEvery = 30 * time.Second

// knownRevocations lists the certificates EasyRMM itself revoked on the computer since the time, that are still revoked: the
// audit rows of the revoke and the reinstate actions, in order.
func (s *Service) knownRevocations(ctx context.Context, device uuid.UUID, since time.Time) ([]KnownRevocation, error) {
	type row struct {
		action string
		serial string
		reason string
		at     time.Time
	}
	var rows []row
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rs, err := tx.Query(ctx, `SELECT action, coalesce(details->'params'->>'serial', ''), coalesce(details->'params'->>'reason', ''), occurred_at
			FROM audit_log WHERE device_id = $1 AND outcome = 'success' AND occurred_at > $2
			  AND action IN ('winmod.certificate_authority.certificate_revoke', 'winmod.certificate_authority.certificate_unrevoke')
			ORDER BY occurred_at, id`, device, since)
		if err != nil {
			return err
		}
		defer rs.Close()
		for rs.Next() {
			var r row
			if err := rs.Scan(&r.action, &r.serial, &r.reason, &r.at); err != nil {
				return err
			}
			rows = append(rows, r)
		}
		return rs.Err()
	})
	if err != nil {
		return nil, err
	}
	live := map[string]KnownRevocation{}
	var order []string
	for _, r := range rows {
		if r.serial == "" {
			continue
		}
		if strings.HasSuffix(r.action, "certificate_unrevoke") {
			delete(live, r.serial)
			continue
		}
		if _, seen := live[r.serial]; !seen {
			order = append(order, r.serial)
		}
		live[r.serial] = KnownRevocation{Serial: r.serial, Reason: r.reason, At: r.at.UTC()}
	}
	out := []KnownRevocation{}
	for _, serial := range order {
		if k, ok := live[serial]; ok {
			out = append(out, k)
		}
	}
	return out, nil
}

// PreviewRestore says what the server knows before a restore: the revocations it will send, and the refusals it can already
// see. The computer checks the rest (the CA's name, the certificate hashes, the operating system, the CRL gap).
func (s *Service) PreviewRestore(ctx context.Context, c access.Caller, backupID uuid.UUID) (*RestorePreview, error) {
	b, err := s.GetBackup(ctx, c, backupID)
	if err != nil {
		return nil, err
	}
	if err := need(c, rbac.PermCAManage, b.OrganizationID, b.SiteID); err != nil {
		return nil, err
	}
	p := &RestorePreview{BackupID: b.ID, Refusals: []string{}}
	if b.Status != StatusReady {
		p.Refusals = append(p.Refusals, "backup_not_ready")
	}
	if b.DeviceID == nil {
		p.Refusals = append(p.Refusals, "device_removed")
		return p, nil
	}
	if b.BackupTime != nil {
		ks, err := s.knownRevocations(ctx, *b.DeviceID, *b.BackupTime)
		if err != nil {
			return nil, err
		}
		p.KnownRevocations = len(ks)
	}
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM ca_restores WHERE device_id = $1 AND status = 'running')`, *b.DeviceID).Scan(&p.Open)
	})
	if p.Open {
		p.Refusals = append(p.Refusals, "restore_running")
	}
	return p, err
}

// StartRestore starts a restore in place: tier 3. It needs ca.manage, a step-up, the computer's name typed and the CA's name
// typed. No keystore is needed, since the database restore uses no password. The backup must be stored, from this very
// computer, and no other backup or restore of it may be running.
func (s *Service) StartRestore(ctx context.Context, c access.Caller, backupID uuid.UUID, in RestoreInput) (*Restore, error) {
	b, err := s.GetBackup(ctx, c, backupID)
	if err != nil {
		return nil, err
	}
	if err := need(c, rbac.PermCAManage, b.OrganizationID, b.SiteID); err != nil {
		return nil, err
	}
	switch {
	case b.Status != StatusReady || b.BackupTime == nil:
		return nil, apperr.Conflict("backup_not_ready", "This backup is not stored yet.")
	case b.DeviceID == nil:
		return nil, apperr.Conflict("device_removed", "The computer this backup came from is gone. A backup is restored onto a rebuilt server in a later release.")
	}
	f := apperr.Fields{}
	f.Check(strings.EqualFold(strings.TrimSpace(in.ConfirmCA), b.CAName), "confirmCa", "Type the CA's name to confirm.")
	f.Check(strings.EqualFold(strings.TrimSpace(in.ConfirmComputer), strings.TrimSpace(b.DeviceName)), "confirmComputer", "Type the computer's name to confirm.")
	if err := f.Err(); err != nil {
		return nil, err
	}
	d, err := s.loadDevice(ctx, c, *b.DeviceID)
	if err != nil {
		return nil, err
	}
	f = apperr.Fields{}
	f.Check(strings.EqualFold(strings.TrimSpace(in.ConfirmComputer), d.Name), "confirmComputer", "Type the computer's name to confirm.")
	if err := f.Err(); err != nil {
		return nil, err
	}
	if err := s.needStepUp(ctx); err != nil {
		return nil, err
	}
	known, err := s.knownRevocations(ctx, d.ID, *b.BackupTime)
	if err != nil {
		return nil, err
	}
	id := uuid.New()
	opts, _ := json.Marshal(in.Options)
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var open int
		if err := tx.QueryRow(ctx, `SELECT (SELECT count(*) FROM ca_restores WHERE device_id = $1 AND status = 'running')
			+ (SELECT count(*) FROM ca_backups WHERE device_id = $1 AND status IN ('running', 'received'))`, d.ID).Scan(&open); err != nil {
			return err
		}
		if open > 0 {
			return apperr.Conflict("restore_running", "A backup or a restore of this computer is already running.")
		}
		if _, err := tx.Exec(ctx, `INSERT INTO ca_restores (id, organization_id, site_id, backup_id, device_id, device_name, ca_name, kind, status, options, created_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7, 'in_place', 'running', $8, $9)`, id, d.Org, d.Site, b.ID, d.ID, d.Name, b.CAName, opts, c.Actor.Label); err != nil {
			return err
		}
		return s.auditEvent(ctx, tx, c.Actor, AuditRestoreStarted, audit.Success, d.Org, d.Site, &d.ID, "ca_restore", id, map[string]any{
			"backup": b.ID.String(), "restoreConfig": in.Options.RestoreConfig, "restoreTemplates": in.Options.RestoreTemplates,
			"ackOutside": in.Options.AckOutside, "knownRevocations": len(known)})
	})
	if err != nil {
		if database.IsUniqueViolation(err) {
			return nil, apperr.Conflict("restore_running", "A restore of this computer is already running.")
		}
		return nil, err
	}
	var crl any
	if b.CRLNumber != nil {
		crl = *b.CRLNumber
	}
	var hashes []string
	_ = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT ca_cert_hashes FROM ca_backups WHERE id = $1`, b.ID).Scan(&hashes)
	})
	params, _ := json.Marshal(map[string]any{
		"opId": id.String(), "caName": b.CAName, "backupTime": b.BackupTime.UTC().Format(time.RFC3339), "device": d.Name, "crlNumber": crl,
		"maxCrlGap": MaxCRLGap, "caThumbprint": b.CAThumbprint, "osBuild": b.OSBuild,
		"restoreConfig": in.Options.RestoreConfig, "restoreTemplates": in.Options.RestoreTemplates, "ackOutside": in.Options.AckOutside,
	})
	confirm := ActionRestore + ":" + d.Name
	run, err := s.jobs.RunWinmod(ctx, c, jobs.WinmodInput{DeviceID: d.ID, Action: ActionRestore, Params: params, Confirm: confirm,
		Inject: map[string]any{ParamKnownRevocations: known, ParamParts: partsParam(b.Parts), ParamCACertHashes: hashes}, Inputs: s.inputsFor(b)})
	if err != nil {
		_ = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			_, e := tx.Exec(ctx, `DELETE FROM ca_restores WHERE id = $1 AND run_id IS NULL`, id)
			return e
		})
		return nil, err
	}
	if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, e := tx.Exec(ctx, `UPDATE ca_restores SET job_id = $2, run_id = $3 WHERE id = $1`, id, run.JobID, run.RunID)
		return e
	}); err != nil {
		return nil, err
	}
	return s.GetRestore(ctx, c, id)
}

const restoreColumns = `r.id, r.organization_id, r.site_id, r.backup_id, r.device_id, r.device_name, r.ca_name, r.kind, r.status, r.options, r.journal, r.reapplied,
	r.reason, r.created_by, r.created_at, r.finished_at`

func scanRestore(row pgx.Row) (*Restore, error) {
	var r Restore
	err := row.Scan(&r.ID, &r.OrganizationID, &r.SiteID, &r.BackupID, &r.DeviceID, &r.DeviceName, &r.CAName, &r.Kind, &r.Status, &r.Options, &r.Journal, &r.Reapplied,
		&r.Reason, &r.CreatedBy, &r.CreatedAt, &r.FinishedAt)
	return &r, err
}

// GetRestore reads a restore the caller may see (ca.view).
func (s *Service) GetRestore(ctx context.Context, c access.Caller, id uuid.UUID) (*Restore, error) {
	var out *Restore
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		r, err := scanRestore(tx.QueryRow(ctx, `SELECT `+restoreColumns+` FROM ca_restores r WHERE r.id = $1`, id))
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		if !c.Can(rbac.PermCAView, rbac.Site(r.OrganizationID, r.SiteID)) {
			return apperr.NotFound()
		}
		out = r
		return nil
	})
	return out, err
}

// ListRestores lists a computer's restores, newest first.
func (s *Service) ListRestores(ctx context.Context, c access.Caller, deviceID uuid.UUID) ([]*Restore, error) {
	d, err := s.loadDevice(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermCAView, rbac.Site(d.Org, d.Site)) {
		return nil, apperr.NotFound()
	}
	out := []*Restore{}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+restoreColumns+` FROM ca_restores r WHERE r.device_id = $1 ORDER BY r.created_at DESC LIMIT 50`, deviceID)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			r, err := scanRestore(rows)
			if err != nil {
				return err
			}
			out = append(out, r)
		}
		return rows.Err()
	})
	return out, err
}

// onRestoreStarted records what the restore action said: that it handed the work to the task, or why it did not.
func (s *Service) onRestoreStarted(ctx context.Context, tx pgx.Tx, ev jobs.WinmodResultEvent) error {
	if ev.Result != nil && ev.Result.OK {
		return nil // the task is running; its journal says the rest
	}
	code := "script_failed"
	if ev.Result != nil && ev.Result.Error != nil {
		code = ev.Result.Error.Code
	}
	_, err := s.endRestoreTx(ctx, tx, `r.run_id = $1`, ev.RunID, RestoreFailed, code, nil, nil)
	return err
}

// onRestoreStatus applies the journal the computer reported.
func (s *Service) onRestoreStatus(ctx context.Context, tx pgx.Tx, ev jobs.WinmodResultEvent) error {
	var id uuid.UUID
	err := tx.QueryRow(ctx, `SELECT id FROM ca_restores WHERE status_run_id = $1 FOR UPDATE`, ev.RunID).Scan(&id)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE ca_restores SET status_run_id = NULL WHERE id = $1`, id); err != nil {
		return err
	}
	if ev.Result == nil || !ev.Result.OK {
		return nil // asked again at the next poll
	}
	var st RestoreStatus
	if json.Unmarshal(ev.Result.Data, &st) != nil {
		return nil //nolint:nilerr // an answer that cannot be read is asked for again at the next poll
	}
	steps, _ := json.Marshal(st.Steps)
	if st.Steps == nil {
		steps = []byte("[]")
	}
	reapplied := st.Reapplied
	if len(reapplied) == 0 {
		reapplied = json.RawMessage(`{}`)
	}
	switch st.State {
	case RestoreSucceeded, RestoreRolledBack, RestoreFailed:
		_, err := s.endRestoreTx(ctx, tx, `r.id = $1`, id, st.State, truncate(st.Reason, 200), steps, reapplied)
		return err
	}
	_, err = tx.Exec(ctx, `UPDATE ca_restores SET journal = $2, reapplied = $3 WHERE id = $1`, id, steps, reapplied)
	return err
}

// endRestoreTx ends a running restore (if it is still running), audits it, and raises the alert when it did not succeed.
func (s *Service) endRestoreTx(ctx context.Context, tx pgx.Tx, where string, arg any, state, reason string, journal, reapplied []byte) (*Restore, error) {
	if journal == nil {
		journal = []byte("null")
	}
	if reapplied == nil {
		reapplied = []byte("null")
	}
	r, err := scanRestore(tx.QueryRow(ctx, `UPDATE ca_restores r SET status = $2, reason = $3, finished_at = now(),
			journal = CASE WHEN $4::jsonb = 'null'::jsonb THEN r.journal ELSE $4::jsonb END,
			reapplied = CASE WHEN $5::jsonb = 'null'::jsonb THEN r.reapplied ELSE $5::jsonb END
		WHERE `+where+` AND r.status = 'running' RETURNING `+restoreColumns, arg, state, reason, journal, reapplied))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	out := audit.Success
	if state != RestoreSucceeded {
		out = audit.Failure
	}
	if err := s.auditEvent(ctx, tx, audit.SystemActor("ca_backups"), AuditRestoreEnded, out, r.OrganizationID, r.SiteID, r.DeviceID, "ca_restore", r.ID, map[string]any{"state": state, "code": reason}); err != nil {
		return nil, err
	}
	if r.DeviceID != nil && state != RestoreSucceeded {
		err = raiseAlert(ctx, tx, *r.DeviceID, AlertFailed, "CA restore did not finish", r.ID.String(), r.CAName, "critical",
			"The restore of "+r.CAName+" on "+r.DeviceName+" ended "+strings.ReplaceAll(state, "_", " ")+".")
	}
	return r, err
}

// pollRestores asks for the journal of each running restore whose last answer is old enough, and ends a restore whose
// start never ran.
func (s *Service) pollRestores(ctx context.Context) error {
	type item struct {
		id, device uuid.UUID
	}
	var due []item
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		due = nil
		// A restore whose own run ended without a result never started.
		dead, err := tx.Query(ctx, `SELECT r.id FROM ca_restores r JOIN job_runs j ON j.id = r.run_id
			WHERE r.status = 'running' AND j.status IN ('failed', 'timed_out', 'canceled', 'expired', 'lost')`)
		if err != nil {
			return err
		}
		var ended []uuid.UUID
		for dead.Next() {
			var id uuid.UUID
			if err := dead.Scan(&id); err != nil {
				dead.Close()
				return err
			}
			ended = append(ended, id)
		}
		dead.Close()
		if err := dead.Err(); err != nil {
			return err
		}
		for _, id := range ended {
			if _, err := s.endRestoreTx(ctx, tx, `r.id = $1`, id, RestoreFailed, "not_started", nil, nil); err != nil {
				return err
			}
		}
		rows, err := tx.Query(ctx, `SELECT r.id, r.device_id FROM ca_restores r JOIN job_runs j ON j.id = r.run_id
			WHERE r.status = 'running' AND r.device_id IS NOT NULL AND j.status = 'succeeded' AND r.status_run_id IS NULL
			  AND (r.polled_at IS NULL OR r.polled_at < $1)`, s.now().Add(-restorePollEvery))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var x item
			if err := rows.Scan(&x.id, &x.device); err != nil {
				return err
			}
			due = append(due, x)
		}
		return rows.Err()
	})
	if err != nil {
		return err
	}
	for _, x := range due {
		params, _ := json.Marshal(map[string]any{"opId": x.id.String()})
		run, err := s.jobs.RunWinmod(ctx, system(), jobs.WinmodInput{DeviceID: x.device, Action: ActionRestoreState, Params: params, Automatic: true})
		if err != nil {
			s.log.Debug("cabackups: the restore's journal was not asked for", "restore", x.id, "error", err)
			_ = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
				_, e := tx.Exec(ctx, `UPDATE ca_restores SET polled_at = now() WHERE id = $1`, x.id)
				return e
			})
			continue
		}
		if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			_, e := tx.Exec(ctx, `UPDATE ca_restores SET status_run_id = $2, polled_at = now() WHERE id = $1`, x.id, run.RunID)
			return e
		}); err != nil {
			return err
		}
	}
	// A status run that ended without a result is asked again.
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE ca_restores r SET status_run_id = NULL FROM job_runs j
			WHERE j.id = r.status_run_id AND j.status IN ('failed', 'timed_out', 'canceled', 'expired', 'lost')`)
		return err
	})
}
