package cabackups

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// VerifyKind says which check: the structure of the files (no keystore), or the key (the keystore is open and the
// password is sent to the computer).
type VerifyKind string

const (
	VerifyStructure VerifyKind = "structure"
	VerifyKey       VerifyKind = "key"
)

// partsParam is what the verify and restore actions are told of the parts they find under their inputs.
func partsParam(parts []Part) []PartRef {
	out := make([]PartRef, 0, len(parts))
	for _, p := range parts {
		out = append(out, PartRef{Name: p.Name, Size: p.Size, SHA256: p.SHA256})
	}
	return out
}

// inputsFor returns the hook that stores a backup's parts as the job's inputs, read from the server's disk. It is called
// in the job's transaction, so no run is delivered without them.
func (s *Service) inputsFor(b *Backup) func(ctx context.Context, tx pgx.Tx, o jobs.JobInputOwner) error {
	return func(ctx context.Context, tx pgx.Tx, o jobs.JobInputOwner) error {
		for _, p := range b.Parts {
			f, err := os.Open(filepath.Join(s.backupDir(b.OrganizationID, b.ID), p.Name))
			if err != nil {
				return apperr.Conflict("files_missing", "The backup's files are not on the server any more.")
			}
			_, err = s.jobs.StoreJobInput(ctx, tx, o, partInput+p.Name, f)
			_ = f.Close()
			if err != nil {
				return err
			}
		}
		return nil
	}
}

// StartVerify checks a stored backup on its computer: tier 1, for ca.manage. A structure check needs no keystore. A key check
// opens the password from the keystore, which must be open, and sends it as a secret parameter.
func (s *Service) StartVerify(ctx context.Context, c access.Caller, id uuid.UUID, kind VerifyKind) error {
	b, err := s.GetBackup(ctx, c, id)
	if err != nil {
		return err
	}
	if err := need(c, rbac.PermCAManage, b.OrganizationID, b.SiteID); err != nil {
		return err
	}
	switch {
	case b.Status != StatusReady:
		return apperr.Conflict("backup_not_ready", "This backup is not stored yet.")
	case b.DeviceID == nil:
		return apperr.Conflict("device_removed", "The computer this backup came from is gone, so it cannot be checked there.")
	case kind == VerifyKey && !b.IncludeKey:
		return apperr.Conflict("no_key", "This backup holds no key to check.")
	case kind != VerifyKey && kind != VerifyStructure:
		return apperr.Invalid("kind", "Check the structure or the key.")
	}
	var cred *uuid.UUID
	var inFlight *uuid.UUID
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT b.password_credential_id, CASE WHEN r.status IN ('queued', 'sent', 'running') THEN b.verify_run_id END
			FROM ca_backups b LEFT JOIN job_runs r ON r.id = b.verify_run_id WHERE b.id = $1`, id).Scan(&cred, &inFlight)
	}); err != nil {
		return err
	}
	if inFlight != nil {
		return apperr.Conflict("verify_running", "A check of this backup is already running.")
	}
	action := ActionVerify
	params := map[string]any{"caName": b.CAName, "includeKey": b.IncludeKey, "thumbprint": b.CAThumbprint, "kind": string(kind)}
	var secret *keystore.JobSecret
	if kind == VerifyKey {
		action = ActionVerifyKey
		if cred == nil {
			return apperr.Conflict("no_password", "This backup's password is not kept.")
		}
		secret, err = s.ks.ReadForJob(ctx, system(), *cred, []string{keystore.KindCABackup}, "ca_backup_verify", map[string]any{"backup": id.String()})
		if err != nil {
			return err
		}
		defer secret.Wipe()
		params["password"] = string(secret.Secret)
	}
	raw, err := json.Marshal(params)
	if err != nil {
		return err
	}
	run, err := s.jobs.RunWinmod(ctx, c, jobs.WinmodInput{DeviceID: *b.DeviceID, Action: action, Params: raw,
		Inject: map[string]any{ParamParts: partsParam(b.Parts)}, Inputs: s.inputsFor(b)})
	if err != nil {
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE ca_backups SET verify_run_id = $2, verify_kind = $3 WHERE id = $1`, id, run.RunID, string(kind))
		return err
	})
}

// onVerifyResult records what a check found.
func (s *Service) onVerifyResult(ctx context.Context, tx pgx.Tx, ev jobs.WinmodResultEvent) error {
	var b Backup
	var kind string
	var hashes []string
	err := tx.QueryRow(ctx, `SELECT id, organization_id, site_id, device_id, ca_cert_hashes, verify_kind FROM ca_backups WHERE verify_run_id = $1 FOR UPDATE`, ev.RunID).
		Scan(&b.ID, &b.OrganizationID, &b.SiteID, &b.DeviceID, &hashes, &kind)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	ok, note := judgeVerify(ev, kind, hashes)
	col := "structure_verified_at"
	if kind == string(VerifyKey) {
		col = "key_verified_at"
	}
	set := "verify_note = $2, verify_run_id = NULL, verify_kind = NULL"
	if ok {
		set += ", " + col + " = now()"
	}
	if _, err := tx.Exec(ctx, `UPDATE ca_backups SET `+set+` WHERE id = $1`, b.ID, note); err != nil {
		return err
	}
	out := audit.Success
	if !ok {
		out = audit.Failure
	}
	return s.auditEvent(ctx, tx, audit.SystemActor("ca_backups"), AuditVerified, out, b.OrganizationID, b.SiteID, b.DeviceID, "ca_backup", b.ID, map[string]any{"kind": kind, "ok": ok})
}

// judgeVerify decides a check's outcome from the result, and writes the note a person reads when it failed. A key check
// also needs the key's thumbprint to be one of the CA's certificate hashes the backup recorded.
func judgeVerify(ev jobs.WinmodResultEvent, kind string, hashes []string) (bool, string) {
	if ev.Result == nil || !ev.Result.OK {
		code := "script_failed"
		if ev.Result != nil && ev.Result.Error != nil {
			code = ev.Result.Error.Code
		}
		return false, "The check could not run (" + code + ")."
	}
	var r VerifyResult
	if json.Unmarshal(ev.Result.Data, &r) != nil {
		return false, "The check's answer could not be read."
	}
	if !r.OK {
		for _, c := range r.Checks {
			if !c.OK {
				return false, truncate("Failed: "+c.Name+". "+c.Note, 300)
			}
		}
		return false, "The check failed."
	}
	if kind == string(VerifyKey) {
		found := false
		for _, h := range hashes {
			if strings.EqualFold(h, r.Thumbprint) {
				found = true
			}
		}
		if !found || r.Thumbprint == "" {
			return false, "The key in the backup does not belong to this CA."
		}
	}
	return true, ""
}

// sweepVerifies ends the checks whose run ended without a result.
func (s *Service) sweepVerifies(ctx context.Context) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE ca_backups b SET verify_run_id = NULL, verify_kind = NULL, verify_note = 'The check did not finish.'
			FROM job_runs r WHERE r.id = b.verify_run_id AND r.status IN ('failed', 'timed_out', 'canceled', 'expired', 'lost')`)
		return err
	})
}
