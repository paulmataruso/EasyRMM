package cabackups

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Jobs is what the service asks of the jobs service: it starts the actions, and reads the files a backup run handed back
// (WP-M2's file API).
type Jobs interface {
	RunWinmod(ctx context.Context, c access.Caller, in jobs.WinmodInput) (*jobs.WinmodRun, error)
	RunFiles(ctx context.Context, run uuid.UUID) ([]jobs.RunFile, error)
	OpenRunFile(ctx context.Context, run uuid.UUID, name string) (io.ReadCloser, jobs.RunFile, error)
	DeleteRunFiles(ctx context.Context, run uuid.UUID) error
	StoreJobInput(ctx context.Context, tx pgx.Tx, o jobs.JobInputOwner, name string, r io.Reader) (agentproto.JobInput, error)
	DeleteJobInputs(ctx context.Context, job uuid.UUID) error
}

// Keystore is what the service asks of the keystore (WP-K).
type Keystore interface {
	OrgCredentialKey(ctx context.Context, org uuid.UUID) (*keystore.CredentialKey, error)
	StoreSealedCredential(ctx context.Context, c access.Caller, in keystore.SealedCredential) (*keystore.Credential, error)
	DeleteCredential(ctx context.Context, c access.Caller, id uuid.UUID) error
	RevealCredential(ctx context.Context, c access.Caller, id uuid.UUID, in keystore.RevealInput) (*keystore.RevealResult, error)
	ReadForJob(ctx context.Context, c access.Caller, credential uuid.UUID, kinds []string, purpose string, details map[string]any) (*keystore.JobSecret, error)
}

// StepUp checks the request's session for a step-up (httpapi.Sessions.VerifyStepUp).
type StepUp interface {
	VerifyStepUp(ctx context.Context) error
}

// Service keeps the policies, backups and restores.
type Service struct {
	db      *database.DB
	audit   *audit.Logger
	jobs    Jobs
	ks      Keystore
	stepUp  StepUp
	dataDir string
	log     *slog.Logger
	now     func() time.Time
}

// New returns the service. dataDir is the server's data folder: the parts of a backup are kept in <dataDir>/ca-backups.
func New(db *database.DB, auditLog *audit.Logger, j Jobs, ks Keystore, dataDir string, log *slog.Logger) *Service {
	return &Service{db: db, audit: auditLog, jobs: j, ks: ks, dataDir: dataDir, log: log, now: time.Now}
}

// SetStepUp gives the service the session's step-up check. Without it nothing that needs a step-up is allowed.
func (s *Service) SetStepUp(v StepUp) { s.stepUp = v }

func system() access.Caller { return access.System("ca_backups") }

// root is the folder the server keeps backups in.
func (s *Service) root() string { return filepath.Join(s.dataDir, "ca-backups") }

// backupDir is where one backup's parts are kept.
func (s *Service) backupDir(org, backup uuid.UUID) string {
	return filepath.Join(s.root(), org.String(), backup.String())
}

// needStepUp refuses unless the request's session is stepped up.
func (s *Service) needStepUp(ctx context.Context) error {
	if s.stepUp == nil {
		return apperr.Conflict("step_up_required", "This action needs step-up authentication, which is not available yet.")
	}
	return s.stepUp.VerifyStepUp(ctx)
}

// device is the facts about a computer the service needs.
type device struct {
	ID, Org, Site uuid.UUID
	Name          string
	Zone          string
}

// loadDevice reads a computer the caller may see; a computer the caller cannot see is not found.
func (s *Service) loadDevice(ctx context.Context, c access.Caller, id uuid.UUID) (device, error) {
	d := device{ID: id}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT d.organization_id, d.site_id, d.name, coalesce(nullif(s.timezone, ''), o.timezone, 'UTC')
			FROM devices d JOIN sites s ON s.id = d.site_id JOIN organizations o ON o.id = d.organization_id WHERE d.id = $1`, id).
			Scan(&d.Org, &d.Site, &d.Name, &d.Zone)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return d, apperr.NotFound()
	}
	return d, err
}

// need checks a permission at the computer's site; a caller who cannot even view it gets not found.
func need(c access.Caller, perm rbac.Permission, org, site uuid.UUID) error {
	if c.Can(perm, rbac.Site(org, site)) {
		return nil
	}
	if c.Can(rbac.PermCAView, rbac.Site(org, site)) {
		return apperr.Forbidden()
	}
	return apperr.NotFound()
}

// auditEvent writes one audit row about a backup or policy.
func (s *Service) auditEvent(ctx context.Context, tx pgx.Tx, actor audit.Actor, action string, outcome audit.Outcome, org, site uuid.UUID, device *uuid.UUID, target string, id uuid.UUID, details map[string]any) error {
	e := audit.Event{Actor: actor, Action: action, Outcome: outcome, OrganizationID: org, SiteID: site, TargetType: target, TargetID: id.String(), Details: details}
	if device != nil {
		e.DeviceID = *device
	}
	return s.audit.Write(ctx, tx, e)
}

// ensureDir makes a folder only the server's user can use.
func ensureDir(p string) error { return os.MkdirAll(p, 0o700) }
