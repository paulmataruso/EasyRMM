package cabackups

import (
	"archive/zip"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// LinkPath is where a download link points; the token follows.
const LinkPath = "/api/v1/ca-backups/download/"

// twoPerson says the organization has the two-person rule on: the rule that governs recovery-key reads and credential
// exports (keystore_org_settings.two_person).
func (s *Service) twoPerson(ctx context.Context, org uuid.UUID) (bool, error) {
	on := false
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `SELECT two_person FROM keystore_org_settings WHERE organization_id = $1`, org).Scan(&on)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	})
	return on, err
}

// useApproval spends an approval in the transaction of the act it covers: it must be the caller's, for this backup and
// purpose, approved within the hour, and not used.
func (s *Service) useApproval(ctx context.Context, tx pgx.Tx, c access.Caller, b *Backup, purpose string, approval *uuid.UUID) error {
	if approval == nil {
		return apperr.Conflict("approval_required", "A second administrator has to approve this first: ask for an approval, and use it within an hour.")
	}
	tag, err := tx.Exec(ctx, `UPDATE ca_backup_approvals SET state = 'used'
		WHERE id = $1 AND backup_id = $2 AND purpose = $3 AND requested_by = $4 AND state = 'approved' AND decided_at > $5`,
		*approval, b.ID, purpose, c.Principal.UserID, s.now().Add(-ApprovalTTL))
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return apperr.Conflict("approval_required", "A second administrator has to approve this first, and an approval is good for an hour and one use.")
	}
	return nil
}

// RequestApproval asks for a second person's approval to download a key-bearing backup or to see its password. It applies only
// where the organization has the two-person rule on.
func (s *Service) RequestApproval(ctx context.Context, c access.Caller, backupID uuid.UUID, purpose, reason string) (*Approval, error) {
	b, err := s.GetBackup(ctx, c, backupID)
	if err != nil {
		return nil, err
	}
	if err := need(c, rbac.PermCAManage, b.OrganizationID, b.SiteID); err != nil {
		return nil, err
	}
	if c.IsSystem() || c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	if purpose != PurposeDownload && purpose != PurposePassword {
		return nil, apperr.Invalid("purpose", "Ask for the download or the password.")
	}
	if err := s.needStepUp(ctx); err != nil {
		return nil, err
	}
	reason = cleanReason(reason)
	if reason == "" {
		return nil, apperr.Invalid("reason", "Say why, in at most 200 characters.")
	}
	on, err := s.twoPerson(ctx, b.OrganizationID)
	if err != nil {
		return nil, err
	}
	if !b.IncludeKey || !on {
		return nil, apperr.Conflict("approval_not_needed", "This needs no second person's approval.")
	}
	id := uuid.New()
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `INSERT INTO ca_backup_approvals (id, organization_id, backup_id, purpose, requested_by, requested_label, reason, expires_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`, id, b.OrganizationID, b.ID, purpose, c.Principal.UserID, c.Actor.Label, reason, s.now().Add(RequestTTL)); err != nil {
			return err
		}
		return s.auditEvent(ctx, tx, c.Actor, AuditApprovalAsk, audit.Success, b.OrganizationID, b.SiteID, b.DeviceID, "ca_backup", b.ID,
			map[string]any{"approval": id.String(), "purpose": purpose, "reason": reason})
	})
	if err != nil {
		return nil, err
	}
	return s.getApproval(ctx, c, id)
}

func (s *Service) approvals(ctx context.Context, c access.Caller, where string, arg any) ([]Approval, error) {
	out := []Approval{}
	now := s.now()
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT a.id, a.backup_id, a.organization_id, a.purpose, a.requested_by, a.requested_label, a.reason, a.state, a.decided_label,
				a.created_at, a.expires_at, a.decided_at
			FROM ca_backup_approvals a WHERE `+where+` ORDER BY a.created_at DESC LIMIT 50`, arg)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var a Approval
			var by, org uuid.UUID
			if err := rows.Scan(&a.ID, &a.BackupID, &org, &a.Purpose, &by, &a.Requester, &a.Reason, &a.State, &a.Approver, &a.CreatedAt, &a.ExpiresAt, &a.DecidedAt); err != nil {
				return err
			}
			if !c.CanInOrg(rbac.PermCAView, org) && !c.Can(rbac.PermRecoveryKeyApprove, rbac.Org(org)) {
				continue
			}
			if c.Principal != nil {
				a.Mine = by == c.Principal.UserID
				a.CanDecide = !a.Mine && a.State == "pending" && a.ExpiresAt.After(now) && c.Can(rbac.PermRecoveryKeyApprove, rbac.Org(org))
				a.Usable = a.Mine && a.State == "approved" && a.DecidedAt != nil && now.Sub(*a.DecidedAt) < ApprovalTTL
			}
			if a.State == "pending" && !a.ExpiresAt.After(now) {
				a.State = "expired"
			}
			out = append(out, a)
		}
		return rows.Err()
	})
	return out, err
}

func (s *Service) getApproval(ctx context.Context, c access.Caller, id uuid.UUID) (*Approval, error) {
	as, err := s.approvals(ctx, c, `a.id = $1`, id)
	if err != nil {
		return nil, err
	}
	if len(as) == 0 {
		return nil, apperr.NotFound()
	}
	return &as[0], nil
}

// ListApprovals lists a backup's recent approval requests.
func (s *Service) ListApprovals(ctx context.Context, c access.Caller, backupID uuid.UUID) ([]Approval, error) {
	if _, err := s.GetBackup(ctx, c, backupID); err != nil {
		return nil, err
	}
	return s.approvals(ctx, c, `a.backup_id = $1`, backupID)
}

// DecideApproval approves or denies a request: someone other than the requester, who may approve the organization's
// recovery-key reads, after a step-up.
func (s *Service) DecideApproval(ctx context.Context, c access.Caller, id uuid.UUID, approve bool) (*Approval, error) {
	if c.IsSystem() || c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	var org, by, backup uuid.UUID
	var site uuid.UUID
	var device *uuid.UUID
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT a.organization_id, a.requested_by, a.backup_id, b.site_id, b.device_id
			FROM ca_backup_approvals a JOIN ca_backups b ON b.id = a.backup_id WHERE a.id = $1`, id).Scan(&org, &by, &backup, &site, &device)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermRecoveryKeyApprove, rbac.Org(org)) {
		return nil, apperr.NotFound()
	}
	if by == c.Principal.UserID {
		return nil, apperr.Conflict("own_request", "A second person has to decide your request, not you.")
	}
	if err := s.needStepUp(ctx); err != nil {
		return nil, err
	}
	state := "denied"
	if approve {
		state = "approved"
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE ca_backup_approvals SET state = $2, decided_by = $3, decided_label = $4, decided_at = now()
			WHERE id = $1 AND state = 'pending' AND expires_at > $5 AND requested_by <> $3`, id, state, c.Principal.UserID, c.Actor.Label, s.now())
		if err != nil {
			return err
		}
		if tag.RowsAffected() != 1 {
			return apperr.Conflict("request_closed", "That request was already decided or has expired.")
		}
		return s.auditEvent(ctx, tx, c.Actor, AuditApprovalDecide, audit.Success, org, site, device, "ca_backup", backup, map[string]any{"approval": id.String(), "state": state})
	})
	if err != nil {
		return nil, err
	}
	return s.getApproval(ctx, c, id)
}

// DownloadRequest is what a person gives for a download link.
type DownloadRequest struct {
	Reason   string
	Approval *uuid.UUID
	// Session is the signed-in session the link is bound to: the GET needs the same one.
	Session uuid.UUID
}

// CreateDownloadLink makes a one-use link, good for five minutes and for the requesting session only: tier 3 (ca.manage,
// step-up, a reason). A backup that holds the key also needs a second person's approval where the organization has the
// two-person rule on, and raises an alert to the people who see the computer.
func (s *Service) CreateDownloadLink(ctx context.Context, c access.Caller, id uuid.UUID, in DownloadRequest) (*Link, error) {
	b, err := s.GetBackup(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if err := need(c, rbac.PermCAManage, b.OrganizationID, b.SiteID); err != nil {
		return nil, err
	}
	if c.IsSystem() || c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	if b.Status != StatusReady {
		return nil, apperr.Conflict("backup_not_ready", "This backup is not stored yet.")
	}
	if err := s.needStepUp(ctx); err != nil {
		return nil, err
	}
	reason := cleanReason(in.Reason)
	if reason == "" {
		return nil, apperr.Invalid("reason", "Say why, in at most 200 characters.")
	}
	needApproval := false
	if b.IncludeKey {
		if needApproval, err = s.twoPerson(ctx, b.OrganizationID); err != nil {
			return nil, err
		}
	}
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return nil, err
	}
	token := base64.RawURLEncoding.EncodeToString(raw)
	hash := sha256.Sum256([]byte(token))
	expires := s.now().Add(LinkTTL)
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if needApproval {
			if err := s.useApproval(ctx, tx, c, b, PurposeDownload, in.Approval); err != nil {
				return err
			}
		}
		if _, err := tx.Exec(ctx, `DELETE FROM ca_backup_links WHERE expires_at < now() - interval '1 hour'`); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO ca_backup_links (token_hash, backup_id, organization_id, user_id, session_id, expires_at) VALUES ($1, $2, $3, $4, $5, $6)`,
			hash[:], b.ID, b.OrganizationID, c.Principal.UserID, in.Session, expires); err != nil {
			return err
		}
		if b.IncludeKey && b.DeviceID != nil {
			if err := raiseAlert(ctx, tx, *b.DeviceID, AlertKeyDownload, "CA backup with its key: download", uuid.NewString(), b.CAName, "critical",
				c.Actor.Label+" asked to download a backup of "+b.CAName+" that holds the CA's key."); err != nil {
				return err
			}
		}
		return s.auditEvent(ctx, tx, c.Actor, AuditLink, audit.Success, b.OrganizationID, b.SiteID, b.DeviceID, "ca_backup", b.ID,
			map[string]any{"includeKey": b.IncludeKey, "reason": reason, "twoPerson": needApproval})
	})
	if err != nil {
		return nil, err
	}
	return &Link{Path: LinkPath + token, ExpiresAt: expires, HasPassword: b.HasPassword}, nil
}

// Download is a backup ready to be sent: its file name, and a writer of its zip.
type Download struct {
	Filename string
	write    func(io.Writer) error
}

// Stream writes the zip: each part and the manifest, stored as they are (the parts are already compressed).
func (d *Download) Stream(w io.Writer) error { return d.write(w) }

var unsafeName = regexp.MustCompile(`[^A-Za-z0-9._-]+`)

// OpenDownload redeems a link: it must be unused, within its five minutes, made by this person, for this session. The link
// is spent here, before the first byte, so that a second GET gets nothing.
func (s *Service) OpenDownload(ctx context.Context, token string, user, session uuid.UUID, actor audit.Actor) (*Download, error) {
	hash := sha256.Sum256([]byte(token))
	var b *Backup
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var backup uuid.UUID
		err := tx.QueryRow(ctx, `UPDATE ca_backup_links SET used_at = now()
			WHERE token_hash = $1 AND used_at IS NULL AND expires_at > now() AND user_id = $2 AND session_id = $3 RETURNING backup_id`,
			hash[:], user, session).Scan(&backup)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		x, err := scanBackup(tx.QueryRow(ctx, `SELECT `+backupColumns+` FROM ca_backups b WHERE b.id = $1 AND b.status = 'ready'`, backup))
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		b = x
		return s.auditEvent(ctx, tx, actor, AuditDownloaded, audit.Success, b.OrganizationID, b.SiteID, b.DeviceID, "ca_backup", b.ID, map[string]any{"includeKey": b.IncludeKey})
	})
	if err != nil {
		return nil, err
	}
	dir := s.backupDir(b.OrganizationID, b.ID)
	name := unsafeName.ReplaceAllString(strings.Trim(b.CAName, " "), "_") + "-" + time.Now().UTC().Format("2006-01-02")
	if b.BackupTime != nil {
		name = unsafeName.ReplaceAllString(b.CAName, "_") + "-" + b.BackupTime.UTC().Format("2006-01-02-1504")
	}
	names := []string{manifestName}
	for _, p := range b.Parts {
		names = append(names, p.Name)
	}
	return &Download{Filename: "ca-backup-" + name + ".zip", write: func(w io.Writer) error {
		zw := zip.NewWriter(w)
		for _, n := range names {
			f, err := os.Open(filepath.Join(dir, n)) //nolint:gosec // a name the service made, inside its own folder
			if err != nil {
				return err
			}
			e, err := zw.CreateHeader(&zip.FileHeader{Name: n, Method: zip.Store, Modified: time.Now()})
			if err == nil {
				_, err = io.Copy(e, f)
			}
			_ = f.Close()
			if err != nil {
				return err
			}
		}
		return zw.Close()
	}}, nil
}

// PasswordRequest is what a person gives to see a backup's password.
type PasswordRequest struct {
	Reason   string
	Approval *uuid.UUID
}

// ShowPassword opens the password of a key-bearing backup for a person: tier 3. The keystore does the step-up, the reason and
// its own audit record; this adds the approval where the two-person rule is on, an alert, and an audit row of its own. The
// caller wipes the result.
func (s *Service) ShowPassword(ctx context.Context, c access.Caller, id uuid.UUID, in PasswordRequest) (*keystore.RevealResult, error) {
	b, err := s.GetBackup(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if err := need(c, rbac.PermCAManage, b.OrganizationID, b.SiteID); err != nil {
		return nil, err
	}
	if c.IsSystem() || c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	var cred *uuid.UUID
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT password_credential_id FROM ca_backups WHERE id = $1`, id).Scan(&cred)
	}); err != nil {
		return nil, err
	}
	if !b.IncludeKey || cred == nil {
		return nil, apperr.Conflict("no_password", "This backup has no password: it holds no key.")
	}
	if err := s.needStepUp(ctx); err != nil {
		return nil, err
	}
	if cleanReason(in.Reason) == "" {
		return nil, apperr.Invalid("reason", "Say why, in at most 200 characters.")
	}
	on, err := s.twoPerson(ctx, b.OrganizationID)
	if err != nil {
		return nil, err
	}
	if on {
		// The approval is checked first and spent after the reveal succeeded, so that a sealed keystore costs no approval.
		if err := s.checkApproval(ctx, c, b, PurposePassword, in.Approval); err != nil {
			return nil, err
		}
	}
	res, err := s.ks.RevealCredential(ctx, c, *cred, keystore.RevealInput{Purpose: "reveal", Reason: cleanReason(in.Reason)})
	if err != nil {
		return nil, err
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if on {
			if err := s.useApproval(ctx, tx, c, b, PurposePassword, in.Approval); err != nil {
				return err
			}
		}
		if b.DeviceID != nil {
			if err := raiseAlert(ctx, tx, *b.DeviceID, AlertPasswordShow, "CA backup password shown", uuid.NewString(), b.CAName, "critical",
				c.Actor.Label+" looked at the password of a backup of "+b.CAName+" that holds the CA's key."); err != nil {
				return err
			}
		}
		return s.auditEvent(ctx, tx, c.Actor, AuditPasswordShown, audit.Success, b.OrganizationID, b.SiteID, b.DeviceID, "ca_backup", b.ID, map[string]any{"twoPerson": on})
	})
	if err != nil {
		res.Wipe()
		return nil, err
	}
	return res, nil
}

// checkApproval says an approval could be spent now, without spending it.
func (s *Service) checkApproval(ctx context.Context, c access.Caller, b *Backup, purpose string, approval *uuid.UUID) error {
	if approval == nil {
		return apperr.Conflict("approval_required", "A second administrator has to approve this first: ask for an approval, and use it within an hour.")
	}
	var n int
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FROM ca_backup_approvals WHERE id = $1 AND backup_id = $2 AND purpose = $3 AND requested_by = $4
			AND state = 'approved' AND decided_at > $5`, *approval, b.ID, purpose, c.Principal.UserID, s.now().Add(-ApprovalTTL)).Scan(&n)
	})
	if err != nil {
		return err
	}
	if n != 1 {
		return apperr.Conflict("approval_required", "A second administrator has to approve this first, and an approval is good for an hour and one use.")
	}
	return nil
}
