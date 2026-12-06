package cabackups

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

const backupColumns = `b.id, b.organization_id, b.site_id, b.device_id, b.device_name, b.ca_name, b.ca_thumbprint, b.ca_type, b.host_name, b.os_build,
	b.include_key, b.key_provider, b.crl_number, b.backup_time, b.status, b.reason, b.trigger, b.parts, b.size, b.structure_verified_at,
	b.key_verified_at, b.verify_note, b.started_by, b.created_at, b.completed_at, b.password_credential_id IS NOT NULL`

func scanBackup(row pgx.Row) (*Backup, error) {
	var b Backup
	var parts []byte
	err := row.Scan(&b.ID, &b.OrganizationID, &b.SiteID, &b.DeviceID, &b.DeviceName, &b.CAName, &b.CAThumbprint, &b.CAType, &b.HostName, &b.OSBuild,
		&b.IncludeKey, &b.KeyProvider, &b.CRLNumber, &b.BackupTime, &b.Status, &b.Reason, &b.Trigger, &parts, &b.Size, &b.StructureVerifiedAt,
		&b.KeyVerifiedAt, &b.VerifyNote, &b.StartedBy, &b.CreatedAt, &b.CompletedAt, &b.HasPassword)
	if err != nil {
		return nil, err
	}
	b.DeviceRemoved = b.DeviceID == nil
	if err := json.Unmarshal(parts, &b.Parts); err != nil || b.Parts == nil {
		b.Parts = []Part{}
	}
	return &b, nil
}

// GetBackup reads one backup the caller may see.
func (s *Service) GetBackup(ctx context.Context, c access.Caller, id uuid.UUID) (*Backup, error) {
	var out *Backup
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		b, err := scanBackup(tx.QueryRow(ctx, `SELECT `+backupColumns+` FROM ca_backups b WHERE b.id = $1`, id))
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		if !c.Can(rbac.PermCAView, rbac.Site(b.OrganizationID, b.SiteID)) {
			return apperr.NotFound()
		}
		out = b
		return nil
	})
	return out, err
}

// ListBackups lists the backups the caller may see, newest first: a computer's when device is set, an organization's when
// org is. A removed computer's backups are in the organization's list.
func (s *Service) ListBackups(ctx context.Context, c access.Caller, device, org *uuid.UUID, limit int) ([]*Backup, error) {
	if limit < 1 || limit > 500 {
		limit = 200
	}
	var out []*Backup
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		q := `SELECT ` + backupColumns + ` FROM ca_backups b WHERE `
		var arg any
		switch {
		case device != nil:
			q, arg = q+`b.device_id = $1`, *device
		case org != nil:
			q, arg = q+`b.organization_id = $1`, *org
		default:
			return apperr.Invalid("scope", "Say whose backups to list.")
		}
		rows, err := tx.Query(ctx, q+` ORDER BY b.created_at DESC LIMIT $2`, arg, limit)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			b, err := scanBackup(rows)
			if err != nil {
				return err
			}
			if c.Can(rbac.PermCAView, rbac.Site(b.OrganizationID, b.SiteID)) {
				out = append(out, b)
			}
		}
		return rows.Err()
	})
	if out == nil {
		out = []*Backup{}
	}
	return out, err
}

// StartBackup starts a backup of the computer's CA by its policy: tier 1, for a person with ca.manage or for the schedule.
// The schedule is an automatic behavior, so the development scope answers first. A backup that includes the key has the
// organization's credential key injected, so that the computer seals the password to it; the password never reaches the
// server in plain text.
func (s *Service) StartBackup(ctx context.Context, c access.Caller, deviceID uuid.UUID, trigger string) (*Backup, error) {
	d, err := s.loadDevice(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	if c.IsSystem() {
		if !devscope.Allowed(d.Org) {
			return nil, apperr.Conflict("outside_dev_scope", "This organization is outside the scope this server is limited to.")
		}
	} else if err := need(c, rbac.PermCAManage, d.Org, d.Site); err != nil {
		return nil, err
	}
	var pol *Policy
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		p, err := scanPolicy(tx.QueryRow(ctx, `SELECT `+policyColumns+` FROM ca_backup_policies WHERE device_id = $1`, deviceID))
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.Conflict("no_policy", "Set this computer's backup policy first: the CA's name and whether the backup includes its key.")
		}
		pol = p
		return err
	}); err != nil {
		return nil, err
	}
	inject := map[string]any{}
	if pol.IncludeKey {
		key, err := s.ks.OrgCredentialKey(ctx, d.Org)
		if err != nil {
			return nil, err
		}
		if key == nil {
			return nil, apperr.Conflict("keystore_needs_open", "The keystore must be open once to make this organization's key.")
		}
		inject[ParamCredentialKey] = CredentialKey{ID: key.ID, Org: d.Org, PublicKey: key.Public}
	}
	id := uuid.New()
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var open int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM ca_backups WHERE device_id = $1 AND status IN ('running', 'received')`, deviceID).Scan(&open); err != nil {
			return err
		}
		if open > 0 {
			return apperr.Conflict("backup_running", "A backup of this computer is already running.")
		}
		if _, err := tx.Exec(ctx, `INSERT INTO ca_backups (id, organization_id, site_id, device_id, device_name, ca_name, include_key, status, trigger, local_copies, started_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7, 'running', $8, $9, $10)`, id, d.Org, d.Site, d.ID, d.Name, pol.CAName, pol.IncludeKey, trigger, pol.LocalCopies, c.Actor.Label); err != nil {
			return err
		}
		return s.auditEvent(ctx, tx, c.Actor, AuditStarted, audit.Success, d.Org, d.Site, &d.ID, "ca_backup", id, map[string]any{"includeKey": pol.IncludeKey, "trigger": trigger})
	})
	if err != nil {
		return nil, err
	}
	params, _ := json.Marshal(map[string]any{"caName": pol.CAName, "includeKey": pol.IncludeKey, "localCopies": pol.LocalCopies})
	run, err := s.jobs.RunWinmod(ctx, c, jobs.WinmodInput{DeviceID: d.ID, Action: ActionBackup, Params: params, Inject: inject, Automatic: trigger == TriggerScheduled})
	if err != nil {
		if trigger == TriggerManual {
			// Nothing was started: no failed row for a refusal the person sees.
			_ = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
				_, e := tx.Exec(ctx, `DELETE FROM ca_backups WHERE id = $1 AND job_id IS NULL`, id)
				return e
			})
			return nil, err
		}
		s.fail(ctx, id, refusalCode(err))
		return nil, err
	}
	if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, e := tx.Exec(ctx, `UPDATE ca_backups SET job_id = $2, run_id = $3 WHERE id = $1`, id, run.JobID, run.RunID)
		return e
	}); err != nil {
		return nil, err
	}
	return s.GetBackup(ctx, system(), id)
}

// refusalCode is a short reason from an error: an application error's code, otherwise a generic one.
func refusalCode(err error) string {
	if e, ok := apperr.As(err); ok && e.Code != "" {
		return e.Code
	}
	return "not_started"
}

// failTx ends a backup that did not produce one and raises the alert. It reports whether it changed anything.
func (s *Service) failTx(ctx context.Context, tx pgx.Tx, id uuid.UUID, reason string) (*Backup, error) {
	reason = truncate(reason, 200)
	b, err := scanBackup(tx.QueryRow(ctx, `UPDATE ca_backups b SET status = 'failed', reason = $2, completed_at = now(), sealed_password = NULL, parts = '[]', size = 0
		WHERE b.id = $1 AND b.status IN ('running', 'received') RETURNING `+backupColumns, id, reason))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if err := s.auditEvent(ctx, tx, audit.SystemActor("ca_backups"), AuditFailed, audit.Failure, b.OrganizationID, b.SiteID, b.DeviceID, "ca_backup", id, map[string]any{"code": reason}); err != nil {
		return nil, err
	}
	if b.DeviceID != nil {
		err = raiseAlert(ctx, tx, *b.DeviceID, AlertFailed, "CA backup failed", id.String(), b.CAName, "critical",
			"The backup of "+b.CAName+" on "+b.DeviceName+" did not finish ("+reason+").")
	}
	return b, err
}

// fail is failTx in a transaction of its own, and removes anything half made.
func (s *Service) fail(ctx context.Context, id uuid.UUID, reason string) {
	var b *Backup
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) (err error) {
		b, err = s.failTx(ctx, tx, id, reason)
		return err
	})
	if err != nil {
		s.log.Warn("cabackups: ending a failed backup", "backup", id, "error", err)
		return
	}
	if b != nil {
		s.cleanFiles(ctx, b.OrganizationID, id)
	}
}

// cleanFiles removes a backup's folder from the server's disk; a missing folder is fine.
func (s *Service) cleanFiles(_ context.Context, org, id uuid.UUID) {
	if err := os.RemoveAll(s.backupDir(org, id)); err != nil {
		s.log.Warn("cabackups: removing a backup's files", "backup", id, "error", err)
	}
}

func truncate(v string, n int) string {
	r := []rune(v)
	if len(r) <= n {
		return v
	}
	return string(r[:n])
}

// OnResult is the jobs service's hook for a recorded result; it runs in the result's transaction, so it only writes rows.
// The files and the password are taken afterwards by the worker (ingest), where a slow disk holds no transaction.
func (s *Service) OnResult(ctx context.Context, tx pgx.Tx, ev jobs.WinmodResultEvent) error {
	switch ev.Action.Name {
	case ActionBackup:
		return s.onBackupResult(ctx, tx, ev)
	case ActionVerify, ActionVerifyKey:
		return s.onVerifyResult(ctx, tx, ev)
	case ActionRestore:
		return s.onRestoreStarted(ctx, tx, ev)
	case ActionRestoreState:
		return s.onRestoreStatus(ctx, tx, ev)
	}
	return nil
}

func (s *Service) onBackupResult(ctx context.Context, tx pgx.Tx, ev jobs.WinmodResultEvent) error {
	var id uuid.UUID
	var includeKey bool
	err := tx.QueryRow(ctx, `SELECT id, include_key FROM ca_backups WHERE run_id = $1 AND status = 'running' FOR UPDATE`, ev.RunID).Scan(&id, &includeKey)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil // not ours: a read of the module, or a backup already ended
	}
	if err != nil {
		return err
	}
	var res BackupResult
	reason := ""
	switch {
	case ev.Result == nil || !ev.Result.OK:
		reason = "script_failed"
		if ev.Result != nil && ev.Result.Error != nil {
			reason = ev.Result.Error.Code
		}
	case json.Unmarshal(ev.Result.Data, &res) != nil:
		reason = "bad_result"
	default:
		reason = checkBackupResult(&res, includeKey)
	}
	if reason != "" {
		_, err := s.failTx(ctx, tx, id, reason)
		return err
	}
	partsJSON, _ := json.Marshal(res.Parts)
	var sealed []byte
	if res.Password != nil {
		sealed, _ = json.Marshal(res.Password)
	}
	var size int64
	for _, p := range res.Parts {
		size += p.Size
	}
	manifest := res.Manifest
	if len(manifest) == 0 {
		manifest = json.RawMessage(`{}`)
	}
	_, err = tx.Exec(ctx, `UPDATE ca_backups SET status = 'received', reason = '', ca_thumbprint = $2, ca_cert_hashes = $3, ca_type = $4, host_name = $5, os_build = $6,
		key_provider = $7, crl_number = $8, backup_time = $9, parts = $10, size = $11, manifest = $12, sealed_password = $13, ca_name = $14
		WHERE id = $1`, id, res.CAThumbprint, res.CACertHashes, res.CAType, res.HostName, res.OSBuild, res.KeyProvider, res.CRLNumber,
		res.BackupTime.UTC(), partsJSON, size, manifest, nilIfEmpty(sealed), res.CAName)
	return err
}

func nilIfEmpty(b []byte) any {
	if len(b) == 0 {
		return nil
	}
	return b
}

// checkBackupResult returns the code of what is wrong with a result, or "" when it is good enough to store.
func checkBackupResult(r *BackupResult, includeKey bool) string {
	switch {
	case len(r.Parts) == 0 || len(r.Parts) > maxParts:
		return "bad_parts"
	case r.BackupTime.IsZero() || r.CAName == "" || r.CAThumbprint == "":
		return "bad_manifest"
	case len(r.CACertHashes) == 0 || len(r.CACertHashes) > 64:
		return "bad_manifest"
	case r.IncludeKey != includeKey:
		return "key_mismatch"
	case includeKey && (r.Password == nil || r.Password.CredentialID == uuid.Nil || r.Password.KeyID == uuid.Nil):
		return "no_password"
	case !includeKey && r.Password != nil:
		return "key_mismatch"
	}
	seen := map[string]bool{}
	for _, p := range r.Parts {
		if !agentproto.ValidFileName(p.Name) || p.Name == manifestName || seen[p.Name] || p.Size <= 0 || len(p.SHA256) != 64 || strings.ToLower(p.SHA256) != p.SHA256 {
			return "bad_parts"
		}
		seen[p.Name] = true
	}
	return ""
}

// ingest takes a received backup: its files from the run to the server's disk (each checked against its SHA-256), then
// the password's credential, then the state "ready". Any failure before the end removes what was made.
func (s *Service) ingest(ctx context.Context, id uuid.UUID) error {
	var b *Backup
	var run uuid.UUID
	var sealedRaw []byte
	var created time.Time
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		x, err := scanBackup(tx.QueryRow(ctx, `SELECT `+backupColumns+` FROM ca_backups b WHERE b.id = $1 AND b.status = 'received'`, id))
		if err != nil {
			return err
		}
		b = x
		return tx.QueryRow(ctx, `SELECT run_id, sealed_password, created_at FROM ca_backups WHERE id = $1`, id).Scan(&run, &sealedRaw, &created)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if err := s.copyParts(ctx, b, run); err != nil {
		var bad *badFiles
		if errors.As(err, &bad) {
			s.fail(ctx, id, bad.code)
			_ = s.jobs.DeleteRunFiles(ctx, run)
			return nil
		}
		if s.now().Sub(created) > 12*time.Hour {
			s.fail(ctx, id, "files_not_stored")
			return nil
		}
		return err // try again at the next pass
	}
	var credID *uuid.UUID
	if b.IncludeKey {
		if len(sealedRaw) == 0 {
			s.fail(ctx, id, "no_password")
			return nil
		}
		var sp SealedPassword
		if json.Unmarshal(sealedRaw, &sp) != nil {
			s.fail(ctx, id, "no_password")
			return nil //nolint:nilerr // the backup is ended as failed, which is the answer
		}
		if err := s.storePassword(ctx, b, &sp); err != nil {
			if ce, ok := apperr.As(err); ok && ce.Code == "key_rotated" {
				s.fail(ctx, id, "key_rotated")
				return nil
			}
			if s.now().Sub(created) > 12*time.Hour {
				s.fail(ctx, id, "password_not_stored")
				return nil
			}
			return err
		}
		credID = &sp.CredentialID
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE ca_backups SET status = 'ready', password_credential_id = $2, sealed_password = NULL, completed_at = now()
			WHERE id = $1 AND status = 'received'`, id, credID)
		if err != nil || tag.RowsAffected() != 1 {
			return err
		}
		if b.DeviceID != nil {
			if _, err := tx.Exec(ctx, `UPDATE alerts SET status = 'resolved', resolved_at = now(), resolution = 'cleared'
				WHERE device_id = $1 AND kind = ANY ($2) AND status <> 'resolved'`, *b.DeviceID, []string{AlertFailed, AlertOverdue}); err != nil {
				return err
			}
		}
		return s.auditEvent(ctx, tx, audit.SystemActor("ca_backups"), AuditStored, audit.Success, b.OrganizationID, b.SiteID, b.DeviceID, "ca_backup", id,
			map[string]any{"includeKey": b.IncludeKey, "parts": len(b.Parts), "size": b.Size})
	})
	if err != nil {
		return err
	}
	if err := s.jobs.DeleteRunFiles(ctx, run); err != nil {
		s.log.Warn("cabackups: deleting a run's files", "run", run, "error", err)
	}
	s.prune(ctx, b)
	return nil
}

// badFiles is a received backup whose files cannot be right, however often they are read.
type badFiles struct{ code string }

func (e *badFiles) Error() string {
	return "cabackups: the files are not the ones the result named: " + e.code
}
