// Package agentprotection keeps the per-organization settings of Windows
// agent tamper protection (ADR-0116): a switch, and the one password that
// lets an administrator uninstall the agent from a protected computer.
//
// The plaintext password is stored only sealed, so the console can show it to
// someone who steps up again. What the agent gets is an argon2id verifier it
// can check offline, never the password.
package agentprotection

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"golang.org/x/crypto/argon2"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
)

// The audit actions of this package.
const (
	ActionUpdated        = "agent_protection.updated"
	ActionPasswordSet    = "agent_protection.password_set"
	ActionPasswordReveal = "agent_protection.password_reveal"
)

// Password bounds, in characters.
const (
	MinPasswordLength = 8
	MaxPasswordLength = 128
)

// The argon2id cost, which agentproto.TamperParams names.
const (
	argonTime    = 1
	argonMemory  = 64 * 1024
	argonThreads = 4
	argonKeyLen  = 32
	saltLen      = 16
)

// Settings is an organization's tamper-protection state, without the password.
type Settings struct {
	Enabled           bool       `json:"enabled"`
	PasswordSet       bool       `json:"passwordSet"`
	PasswordUpdatedAt *time.Time `json:"passwordUpdatedAt"`
}

// Service reads and writes the settings.
type Service struct {
	db     *database.DB
	audit  *audit.Logger
	sealer *secrets.Sealer
}

// New returns a Service.
func New(db *database.DB, auditLog *audit.Logger, sealer *secrets.Sealer) *Service {
	return &Service{db: db, audit: auditLog, sealer: sealer}
}

func ad(org uuid.UUID) []byte { return []byte("agent-protection:" + org.String()) }

// Derive returns the verifier of a password: argon2id(password, salt).
func Derive(password string, salt []byte) []byte {
	return argon2.IDKey([]byte(password), salt, argonTime, argonMemory, argonThreads, argonKeyLen)
}

func (s *Service) check(c access.Caller, org uuid.UUID) error {
	return c.Require(rbac.PermOrgManage, rbac.Org(org))
}

// Get returns an organization's settings; an organization that never set
// anything has protection off.
func (s *Service) Get(ctx context.Context, c access.Caller, org uuid.UUID) (*Settings, error) {
	if err := s.check(c, org); err != nil {
		return nil, err
	}
	out := &Settings{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := orgExists(ctx, tx, org); err != nil {
			return err
		}
		err := tx.QueryRow(ctx, `SELECT enabled, uninstall_hash IS NOT NULL, pw_updated_at
			FROM agent_protection_settings WHERE organization_id = $1`, org).Scan(&out.Enabled, &out.PasswordSet, &out.PasswordUpdatedAt)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

func orgExists(ctx context.Context, tx pgx.Tx, org uuid.UUID) error {
	var one int
	err := tx.QueryRow(ctx, `SELECT 1 FROM organizations WHERE id = $1`, org).Scan(&one)
	if errors.Is(err, pgx.ErrNoRows) {
		return apperr.NotFound()
	}
	return err
}

// SetEnabled switches protection on or off. It cannot be switched on before a
// password exists: nobody could then uninstall the agent.
func (s *Service) SetEnabled(ctx context.Context, c access.Caller, org uuid.UUID, on bool) (*Settings, error) {
	if err := s.check(c, org); err != nil {
		return nil, err
	}
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := orgExists(ctx, tx, org); err != nil {
			return err
		}
		var set bool
		err := tx.QueryRow(ctx, `SELECT uninstall_hash IS NOT NULL FROM agent_protection_settings WHERE organization_id = $1 FOR UPDATE`, org).Scan(&set)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		if on && !set {
			return apperr.Invalid("enabled", "Set the uninstall password before switching tamper protection on.")
		}
		if _, err := tx.Exec(ctx, `INSERT INTO agent_protection_settings (organization_id) VALUES ($1) ON CONFLICT DO NOTHING`, org); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE agent_protection_settings SET enabled = $2, updated_at = now(), updated_by = $3
			WHERE organization_id = $1`, org, on, userID(c)); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionUpdated, Outcome: audit.Success, OrganizationID: org,
			TargetType: "organization", TargetID: org.String(), Details: map[string]any{"enabled": on}})
	})
	if err != nil {
		return nil, err
	}
	return s.Get(ctx, c, org)
}

// SetPassword sets or rotates the organization's uninstall password. The
// caller has stepped up. The plaintext is neither logged nor audited.
func (s *Service) SetPassword(ctx context.Context, c access.Caller, org uuid.UUID, password string) (*Settings, error) {
	if err := s.check(c, org); err != nil {
		return nil, err
	}
	if n := utf8.RuneCountInString(password); n < MinPasswordLength || n > MaxPasswordLength {
		return nil, apperr.Invalid("password", "The password needs 8 to 128 characters.")
	}
	salt := make([]byte, saltLen)
	if _, err := rand.Read(salt); err != nil {
		return nil, err
	}
	hash := Derive(password, salt)
	sealed, err := s.sealer.Seal([]byte(password), ad(org))
	if err != nil {
		return nil, err
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := orgExists(ctx, tx, org); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO agent_protection_settings
				(organization_id, uninstall_password_ct, uninstall_hash, pw_salt, pw_updated_at, updated_by)
			VALUES ($1, $2, $3, $4, now(), $5)
			ON CONFLICT (organization_id) DO UPDATE SET uninstall_password_ct = $2, uninstall_hash = $3, pw_salt = $4,
				pw_updated_at = now(), updated_at = now(), updated_by = $5`, org, []byte(sealed), hash, salt, userID(c)); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionPasswordSet, Outcome: audit.Success, OrganizationID: org,
			TargetType: "organization", TargetID: org.String()})
	})
	if err != nil {
		return nil, err
	}
	return s.Get(ctx, c, org)
}

// RevealPassword returns the current password to a caller who has stepped
// up, and audits that it was shown.
func (s *Service) RevealPassword(ctx context.Context, c access.Caller, org uuid.UUID) (string, error) {
	if err := s.check(c, org); err != nil {
		return "", err
	}
	var password string
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := orgExists(ctx, tx, org); err != nil {
			return err
		}
		var ct []byte
		err := tx.QueryRow(ctx, `SELECT uninstall_password_ct FROM agent_protection_settings WHERE organization_id = $1`, org).Scan(&ct)
		if errors.Is(err, pgx.ErrNoRows) || (err == nil && ct == nil) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		plain, err := s.sealer.Open(string(ct), ad(org))
		if err != nil {
			return err
		}
		password = string(plain)
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: ActionPasswordReveal, Outcome: audit.Success, OrganizationID: org,
			TargetType: "organization", TargetID: org.String()})
	})
	if err != nil {
		return "", err
	}
	return password, nil
}

// Policy is what a Windows device's heartbeat answer carries: nil while the
// organization has protection off or no verifier.
func (s *Service) Policy(ctx context.Context, org uuid.UUID) (*agentproto.TamperProtection, error) {
	var hash, salt []byte
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT uninstall_hash, pw_salt FROM agent_protection_settings
			WHERE organization_id = $1 AND enabled AND uninstall_hash IS NOT NULL`, org).Scan(&hash, &salt)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &agentproto.TamperProtection{
		Enabled:       true,
		UninstallHash: base64.StdEncoding.EncodeToString(hash),
		Salt:          base64.StdEncoding.EncodeToString(salt),
		Params:        agentproto.TamperParams,
	}, nil
}

func userID(c access.Caller) *uuid.UUID {
	if c.Actor.Type != audit.ActorUser || c.Actor.ID == uuid.Nil {
		return nil
	}
	id := c.Actor.ID
	return &id
}
