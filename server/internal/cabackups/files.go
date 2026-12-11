package cabackups

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// copyParts takes a received backup's files from the run to <data>/ca-backups/<org>/<backup>/ (0600 in a 0700 folder). The
// files the run handed back must be exactly the parts the result named, each with the size and SHA-256 it named. A mismatch
// is a *badFiles: the backup is failed. Any other error is worth trying again.
func (s *Service) copyParts(ctx context.Context, b *Backup, run uuid.UUID) error {
	files, err := s.jobs.RunFiles(ctx, run)
	if err != nil {
		return err
	}
	have := map[string]bool{}
	for _, f := range files {
		if !f.Ready {
			return &badFiles{"file_refused"}
		}
		have[f.Name] = true
	}
	if len(files) != len(b.Parts) {
		return &badFiles{"files_differ"}
	}
	dir := s.backupDir(b.OrganizationID, b.ID)
	if err := ensureDir(dir); err != nil {
		return err
	}
	for _, p := range b.Parts {
		if !have[p.Name] {
			return &badFiles{"files_differ"}
		}
		if err := s.copyOne(ctx, dir, run, p); err != nil {
			if !errors.As(err, new(*badFiles)) {
				return err
			}
			_ = os.RemoveAll(dir)
			return err
		}
	}
	var man json.RawMessage
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT manifest FROM ca_backups WHERE id = $1`, b.ID).Scan(&man)
	}); err != nil {
		return err
	}
	return writeFile(filepath.Join(dir, manifestName), man)
}

func (s *Service) copyOne(ctx context.Context, dir string, run uuid.UUID, p Part) error {
	r, f, err := s.jobs.OpenRunFile(ctx, run, p.Name)
	if err != nil {
		return err
	}
	defer r.Close()
	if f.Size != p.Size || f.SHA256 != p.SHA256 {
		return &badFiles{"files_differ"}
	}
	tmp := filepath.Join(dir, "."+p.Name+".tmp")
	out, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600) //nolint:gosec // a path the service made
	if err != nil {
		return err
	}
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(out, h), r)
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		_ = os.Remove(tmp)
		return err
	}
	if n != p.Size || hex.EncodeToString(h.Sum(nil)) != p.SHA256 {
		_ = os.Remove(tmp)
		return &badFiles{"files_differ"}
	}
	return os.Rename(tmp, filepath.Join(dir, p.Name))
}

// writeFile writes a file only the server's user can read, and flushes it.
func writeFile(path string, data []byte) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600) //nolint:gosec // a path the service made
	if err != nil {
		return err
	}
	_, err = f.Write(data)
	if err == nil {
		err = f.Sync()
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	return err
}

// storePassword keeps the password the computer sealed, as a credential of kind ca_backup at the computer's site. A
// credential that is already there (a second pass after a crash) is the same one.
func (s *Service) storePassword(ctx context.Context, b *Backup, sp *SealedPassword) error {
	name := credentialTag + b.CAName
	if b.BackupTime != nil {
		name += " " + b.BackupTime.UTC().Format("2006-01-02 15:04Z")
	}
	site := b.SiteID
	_, err := s.ks.StoreSealedCredential(ctx, system(), keystore.SealedCredential{
		ID: sp.CredentialID, Org: b.OrganizationID, Site: &site, Name: truncate(name, 800), Kind: keystore.KindCABackup,
		Notes:   "The password of a CA backup that holds the CA's key. Made by EasyRMM; shown only to someone who may manage the CA.",
		Sealed:  keystore.SealedSecret{KeyID: sp.KeyID, Enc: sp.Enc, CT: sp.CT},
		Details: map[string]any{"backup": b.ID.String()},
	})
	if err != nil && database.IsUniqueViolation(err) {
		return nil
	}
	return err
}

// prune removes the backups of a computer past its keep count, oldest first. It never removes the newest verified one,
// so that a long run of unverified backups cannot push the last good one out.
func (s *Service) prune(ctx context.Context, b *Backup) {
	if b.DeviceID == nil {
		return
	}
	keep := DefaultKeep
	var ids []uuid.UUID
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, `SELECT keep_count FROM ca_backup_policies WHERE device_id = $1`, *b.DeviceID).Scan(&keep); err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		rows, err := tx.Query(ctx, `WITH ranked AS (
				SELECT id, row_number() OVER (ORDER BY coalesce(backup_time, created_at) DESC, created_at DESC) AS n,
				       coalesce(structure_verified_at, key_verified_at) IS NOT NULL AS verified
				FROM ca_backups WHERE device_id = $1 AND status = 'ready'),
			protected AS (SELECT id FROM ranked WHERE verified ORDER BY n LIMIT 1)
			SELECT r.id FROM ranked r WHERE r.n > $2 AND r.id NOT IN (SELECT id FROM protected)
				AND NOT EXISTS (SELECT 1 FROM ca_restores x WHERE x.backup_id = r.id AND x.status = 'running')
			ORDER BY r.n DESC`, *b.DeviceID, keep)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			if err := rows.Scan(&id); err != nil {
				return err
			}
			ids = append(ids, id)
		}
		return rows.Err()
	})
	if err != nil {
		s.log.Warn("cabackups: listing the backups past the keep count", "device", *b.DeviceID, "error", err)
		return
	}
	for _, id := range ids {
		if err := s.remove(ctx, id, audit.SystemActor("ca_backups"), AuditPruned); err != nil {
			s.log.Warn("cabackups: pruning a backup", "backup", id, "error", err)
		}
	}
}

// remove deletes a backup: its password's credential, its files, then its row with the audit record.
func (s *Service) remove(ctx context.Context, id uuid.UUID, actor audit.Actor, action string) error {
	var b *Backup
	var cred *uuid.UUID
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		x, err := scanBackup(tx.QueryRow(ctx, `SELECT `+backupColumns+` FROM ca_backups b WHERE b.id = $1`, id))
		if err != nil {
			return err
		}
		b = x
		return tx.QueryRow(ctx, `SELECT password_credential_id FROM ca_backups WHERE id = $1`, id).Scan(&cred)
	}); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		return err
	}
	if cred != nil {
		if err := s.ks.DeleteCredential(ctx, system(), *cred); err != nil && !errors.Is(err, apperr.ErrNotFound) {
			return err
		}
	}
	if err := os.RemoveAll(s.backupDir(b.OrganizationID, id)); err != nil {
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `DELETE FROM ca_backups WHERE id = $1`, id); err != nil {
			return err
		}
		return s.auditEvent(ctx, tx, actor, action, audit.Success, b.OrganizationID, b.SiteID, b.DeviceID, "ca_backup", id,
			map[string]any{"includeKey": b.IncludeKey, "status": b.Status})
	})
}

// DeleteBackup deletes a backup, its files and its password: tier 3 (ca.manage, a step-up and a reason). A backup that a
// restore is using stays until the restore ends.
func (s *Service) DeleteBackup(ctx context.Context, c access.Caller, id uuid.UUID, reason string) error {
	b, err := s.GetBackup(ctx, c, id)
	if err != nil {
		return err
	}
	if err := need(c, rbac.PermCAManage, b.OrganizationID, b.SiteID); err != nil {
		return err
	}
	if err := s.needStepUp(ctx); err != nil {
		return err
	}
	reason = cleanReason(reason)
	if reason == "" {
		return apperr.Invalid("reason", "Say why, in at most 200 characters.")
	}
	if IsOpen(b.Status) {
		return apperr.Conflict("backup_running", "This backup is still being made.")
	}
	var using int
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FROM ca_restores WHERE backup_id = $1 AND status = 'running'`, id).Scan(&using)
	}); err != nil {
		return err
	}
	if using > 0 {
		return apperr.Conflict("restore_running", "A restore is using this backup.")
	}
	return s.remove(ctx, id, c.Actor, AuditDeleted)
}

// IsOpen says whether a backup state is one that still works toward a stored backup.
func IsOpen(status string) bool { return status == StatusRunning || status == StatusReceived }

// cleanReason trims a person's reason to one short line; "" when it is empty or too long.
func cleanReason(v string) string {
	t := docs.CleanLine(v)
	if t == "" || len([]rune(t)) > MaxReason {
		return ""
	}
	return t
}

// sweepOrphanCredentials deletes ca_backup credentials that no backup keeps: one made for a backup that then failed to be
// stored. Credentials younger than an hour are left alone, since a backup that is still being stored holds one for a moment.
func (s *Service) sweepOrphanCredentials(ctx context.Context) (int, error) {
	var ids []uuid.UUID
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT c.id FROM credentials c WHERE c.kind = $1 AND c.created_at < $2
			AND NOT EXISTS (SELECT 1 FROM ca_backups b WHERE b.password_credential_id = c.id)
			AND NOT EXISTS (SELECT 1 FROM ca_backups b WHERE b.sealed_password->>'credentialId' = c.id::text)`,
			keystore.KindCABackup, s.now().Add(-time.Hour))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			if err := rows.Scan(&id); err != nil {
				return err
			}
			ids = append(ids, id)
		}
		return rows.Err()
	})
	if err != nil {
		return 0, err
	}
	n := 0
	for _, id := range ids {
		if err := s.ks.DeleteCredential(ctx, system(), id); err != nil && !errors.Is(err, apperr.ErrNotFound) {
			s.log.Warn("cabackups: deleting an orphaned password", "credential", id, "error", err)
			continue
		}
		n++
	}
	return n, nil
}
