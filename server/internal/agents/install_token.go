package agents

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The one-click agent install of a Hyper-V virtual machine (ADR-0104) needs a deployment token of its own: one use, an hour, no
// kept secret (the console cannot show it again, and nothing else may), and tied to the site the operator chose. The package
// hyperv/agentinstall asks for it here, and is told, in the enrollment's own transaction, when a computer enrolled with it.

// InstallTokenLife is how long a token made for a Hyper-V install can enroll a computer.
const InstallTokenLife = time.Hour

// CreateInstallToken makes a deployment token for one install: a use limit of 1, expiring after life (at most InstallTokenLife), with
// its secret returned once and kept nowhere. The caller needs enrollment.manage at the site. The secret is for the installer's
// environment only; the caller revokes the token whenever the install ends (RevokeInstallToken).
func (s *Service) CreateInstallToken(ctx context.Context, c access.Caller, siteID uuid.UUID, name string, life time.Duration) (id uuid.UUID, secret string, err error) {
	if life <= 0 || life > InstallTokenLife {
		life = InstallTokenLife
	}
	return s.createUnkeptToken(ctx, c, siteID, name, "Hyper-V agent install", 1, life, "hyperv_agent_install")
}

// ImportTokenLife is how long a token made for a TacticalRMM move run can enroll a computer (ADR-0123, section 5).
const ImportTokenLife = 24 * time.Hour

// CreateImportToken makes the deployment token of one site in one TacticalRMM move run: usable maxUses times (the computers chosen
// in the site), expiring after life (at most ImportTokenLife), with its secret returned once and kept nowhere. The caller needs
// enrollment.manage at the site and revokes the token when the run ends.
func (s *Service) CreateImportToken(ctx context.Context, c access.Caller, siteID uuid.UUID, name string, maxUses int, life time.Duration) (uuid.UUID, string, error) {
	if maxUses < 1 {
		return uuid.Nil, "", apperr.Invalid("maxUses", "A token for a move run is for at least one computer.")
	}
	if life <= 0 || life > ImportTokenLife {
		life = ImportTokenLife
	}
	return s.createUnkeptToken(ctx, c, siteID, name, "TacticalRMM import", maxUses, life, "trmm_import")
}

// createUnkeptToken makes a site's deployment token whose secret is returned once and kept nowhere.
func (s *Service) createUnkeptToken(ctx context.Context, c access.Caller, siteID uuid.UUID, name, defaultName string, maxUses int, life time.Duration,
	purpose string) (id uuid.UUID, secret string, err error) {
	var orgID uuid.UUID
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id FROM sites WHERE id = $1`, siteID).Scan(&orgID)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return uuid.Nil, "", apperr.NotFound()
	}
	if err != nil {
		return uuid.Nil, "", err
	}
	res := rbac.Site(orgID, siteID)
	if !c.Can(rbac.PermSiteView, res) {
		return uuid.Nil, "", apperr.NotFound()
	}
	if err := c.Require(rbac.PermEnrollManage, res); err != nil {
		return uuid.Nil, "", err
	}
	name = clean(name, 200)
	if name == "" {
		name = defaultName
	}
	secret, hash, err := newTokenSecret()
	if err != nil {
		return uuid.Nil, "", err
	}
	var createdBy *uuid.UUID
	if c.Principal != nil {
		createdBy = &c.Principal.UserID
	}
	expires := s.now().Add(life)
	id = uuid.New()
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		// token_sealed is NULL: nothing can show this token again.
		if _, err := tx.Exec(ctx, `INSERT INTO enrollment_tokens (id, organization_id, site_id, name, token_hash, expires_at, max_uses, created_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`, id, orgID, siteID, name, hash, expires, maxUses, createdBy); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "enrollment_token.create", Outcome: audit.Success,
			OrganizationID: orgID, SiteID: siteID, TargetType: "enrollment_token", TargetID: id.String(),
			Details: map[string]any{"name": name, "expiresAt": expires.UTC().Format(time.RFC3339), "maxUses": maxUses, "purpose": purpose}})
	})
	if err != nil {
		return uuid.Nil, "", err
	}
	return id, secret, nil
}

// TokenEnrollment says a computer enrolled with a deployment token of a site: the token, the organization and site it put the
// computer in, and the computer.
type TokenEnrollment struct {
	TokenID uuid.UUID
	Org     uuid.UUID
	Site    uuid.UUID
	Device  uuid.UUID
	Name    string
}

// TokenEnrolled is called in the transaction that creates the computer, after the token's use was counted. An error fails the
// enrollment: the computer is not created and the installer tries again. It must not read the secret (it has none).
type TokenEnrolled func(ctx context.Context, tx pgx.Tx, e TokenEnrollment) error

// OnTokenEnrolled has f called whenever a computer enrolls with a site's deployment token (the Hyper-V agent install's hook,
// which finds the install the token was made for).
func (s *Service) OnTokenEnrolled(f TokenEnrolled) { s.tokenEnrolled = f }
