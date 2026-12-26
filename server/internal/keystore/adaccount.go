package keystore

import (
	"context"
	"errors"
	"regexp"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The Active Directory account (ADR-0125): a stored credential of its own kind,
// at most one for an organization and one for each site, that EasyRMM itself
// uses where a job needs a domain user. A site's account stands in place of the
// organization's for the computers of that site. It is set and removed on its
// own card, with a step-up, and is opened for a job by OpenADAccountTx and
// OpenADAccount alone.

// KindADAccount is the kind of the Active Directory account.
const KindADAccount = "ad_account"

// MaxADPassword is the most characters of the account's password: what the
// actions that take it accept.
const MaxADPassword = 256

// adAccountName is the name the record carries in the credential list.
const adAccountName = "Active Directory account"

// The two ways a domain account is written. Both are also accepted by the
// Windows Backup share account.
var (
	adDownLevel = regexp.MustCompile(`^[A-Za-z0-9._-]{1,64}\\[A-Za-z0-9._$ -]{1,104}$`)
	adPrincipal = regexp.MustCompile(`^[A-Za-z0-9._-]{1,64}@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$`)
)

// ValidADUsername reports whether a name says which domain it belongs to.
func ValidADUsername(s string) bool {
	return adDownLevel.MatchString(s) || (len(s) <= 104 && adPrincipal.MatchString(s))
}

// ADAccount is one level's account. It never holds the password; the user name
// is empty for a caller who may not read credentials.
type ADAccount struct {
	ID        uuid.UUID  `json:"id"`
	Username  string     `json:"username"`
	SetAt     *time.Time `json:"setAt"`
	SetBy     string     `json:"setBy"`
	CanReveal bool       `json:"canReveal"`
}

// ADAccountCard is what the card of an organization or a site shows.
type ADAccountCard struct {
	Level string `json:"level"`
	// OrganizationID and SiteID are what the level is, for the test's choice of a controller.
	OrganizationID uuid.UUID  `json:"-"`
	SiteID         *uuid.UUID `json:"-"`
	// Own is the account set at this level.
	Own *ADAccount `json:"own"`
	// Inherited is the organization's, shown at a site without its own.
	Inherited *ADAccount `json:"inherited"`
	CanManage bool       `json:"canManage"`
	// CanTest says the caller may have a domain controller try the account.
	CanTest bool `json:"canTest"`
}

// ADAccountInput sets or replaces the account. The password is write-only.
type ADAccountInput struct {
	Username string `json:"username"`
	Secret   string `json:"secret"`
}

// ADAccountUse is which account applies to a computer, for a screen that is
// about to use it.
type ADAccountUse struct {
	Applies  bool   `json:"applies"`
	Username string `json:"username"`
	Level    string `json:"level"`
	// Ready says the keystore is open, so the account can be read now.
	Ready bool `json:"ready"`
}

// errSealedAD refuses a job that would need the account while the keystore
// cannot open it. It never falls back to another identity.
var errSealedAD = apperr.Unavailable("keystore_sealed",
	"An Active Directory account is set for this computer, but the keystore is sealed, so nothing was sent. Open the keystore under Settings, Keystore.")

// errADCard refuses a change of the account anywhere but on its card, which
// checks the name and asks for the second factor.
var errADCard = apperr.Invalid("kind", "The Active Directory account is set and removed on its own card.")

// adAccountAt reads the account of exactly one level (site nil is the
// organization's), nil when there is none. It reads with the system's scope:
// a site's technician does not see the organization's rows, and the account
// that applies must not depend on who asks. The organization is always given,
// so that no account of another one is ever found.
func (s *Service) adAccountAt(ctx context.Context, org uuid.UUID, site *uuid.UUID) (*Credential, error) {
	var x Credential
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var err error
		x, err = scanCredential(tx.QueryRow(ctx, `SELECT `+recordColumns+` FROM credentials c
			WHERE c.organization_id = $1 AND c.kind = $2 AND c.site_id IS NOT DISTINCT FROM $3`, org, KindADAccount, site))
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &x, nil
}

// ADAccountFor is the account that applies to a site of an organization: the
// site's own, or the organization's. nil when neither is set.
func (s *Service) ADAccountFor(ctx context.Context, org uuid.UUID, site *uuid.UUID) (*Credential, error) {
	if site != nil {
		x, err := s.adAccountAt(ctx, org, site)
		if err != nil || x != nil {
			return x, err
		}
	}
	return s.adAccountAt(ctx, org, nil)
}

// OpenADAccountTx opens the account that applies to a site, for a job made in
// tx. It answers nil and no error when no account is set, and refuses when one
// is set and cannot be read. The opening is audited as every job's read is.
func (s *Service) OpenADAccountTx(ctx context.Context, tx pgx.Tx, org uuid.UUID, site *uuid.UUID, purpose string, details map[string]any) (*JobSecret, error) {
	x, err := s.ADAccountFor(ctx, org, site)
	if err != nil || x == nil {
		return nil, err
	}
	return s.openAD(ctx, tx, x, purpose, details)
}

// OpenADAccount is OpenADAccountTx for a caller that is in no transaction.
func (s *Service) OpenADAccount(ctx context.Context, org uuid.UUID, site *uuid.UUID, purpose string, details map[string]any) (*JobSecret, error) {
	x, err := s.ADAccountFor(ctx, org, site)
	if err != nil || x == nil {
		return nil, err
	}
	return s.openAD(ctx, nil, x, purpose, details)
}

// OpenADAccountByID opens one level's account for a test of that account. An
// ID that is not an account of the organization is not found.
func (s *Service) OpenADAccountByID(ctx context.Context, tx pgx.Tx, org, id uuid.UUID, purpose string, details map[string]any) (*JobSecret, error) {
	var found bool
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM credentials WHERE id = $1 AND organization_id = $2 AND kind = $3)`,
			id, org, KindADAccount).Scan(&found)
	}); err != nil {
		return nil, err
	}
	if !found {
		return nil, apperr.NotFound()
	}
	return s.openAD(ctx, tx, &Credential{ID: id}, purpose, details)
}

func (s *Service) openAD(ctx context.Context, tx pgx.Tx, x *Credential, purpose string, details map[string]any) (*JobSecret, error) {
	if s.ks == nil || s.ready(ctx) != nil {
		return nil, errSealedAD
	}
	c := access.System("ad_account")
	if tx != nil {
		return s.ReadForJobTx(ctx, tx, c, x.ID, []string{KindADAccount}, purpose, details)
	}
	return s.ReadForJob(ctx, c, x.ID, []string{KindADAccount}, purpose, details)
}

func adView(c access.Caller, x *Credential) *ADAccount {
	if x == nil {
		return nil
	}
	v := &ADAccount{ID: x.ID, Username: x.Username, SetAt: x.SecretSetAt, SetBy: x.UpdatedBy,
		CanReveal: c.Can(rbac.PermDocCredentialReveal, credLevel(x.OrganizationID, x.SiteID))}
	if !v.CanReveal {
		v.Username = ""
	}
	return v
}

// ADAccountCardOf reads the card of an organization or a site.
func (s *Service) ADAccountCardOf(ctx context.Context, c access.Caller, kind string, id uuid.UUID) (*ADAccountCard, error) {
	org, site, err := s.credLevelOf(ctx, c, kind, id)
	if err != nil {
		return nil, err
	}
	where := credLevel(org, site)
	if err := c.Require(rbac.PermDocView, where); err != nil {
		return nil, err
	}
	own, err := s.adAccountAt(ctx, org, site)
	if err != nil {
		return nil, err
	}
	out := &ADAccountCard{Level: kind, OrganizationID: org, SiteID: site, Own: adView(c, own), CanManage: c.Can(rbac.PermDocManage, where)}
	out.CanTest = out.CanManage && c.Can(rbac.PermADManage, where)
	if site != nil && own == nil {
		parent, err := s.adAccountAt(ctx, org, nil)
		if err != nil {
			return nil, err
		}
		out.Inherited = adView(c, parent)
	}
	return out, nil
}

// manageADLevel checks that the caller may change the level's account and has
// stepped up.
func (s *Service) manageADLevel(ctx context.Context, c access.Caller, kind string, id uuid.UUID) (uuid.UUID, *uuid.UUID, error) {
	org, site, err := s.credLevelOf(ctx, c, kind, id)
	if err != nil {
		return uuid.Nil, nil, err
	}
	where := credLevel(org, site)
	if err := c.Require(rbac.PermDocView, where); err != nil {
		return uuid.Nil, nil, err
	}
	if err := c.Require(rbac.PermDocManage, where); err != nil {
		return uuid.Nil, nil, err
	}
	if c.IsSystem() || c.Principal == nil || s.stepUp == nil {
		return uuid.Nil, nil, apperr.Forbidden()
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		return uuid.Nil, nil, err
	}
	return org, site, nil
}

// SetADAccount sets or replaces the account of an organization or a site.
func (s *Service) SetADAccount(ctx context.Context, c access.Caller, kind string, id uuid.UUID, in ADAccountInput) (*ADAccountCard, error) {
	org, site, err := s.manageADLevel(ctx, c, kind, id)
	if err != nil {
		return nil, err
	}
	in.Username = docs.CleanLine(in.Username)
	f := apperr.Fields{}
	f.Check(ValidADUsername(in.Username), "username", `Include the domain: DOMAIN\user or user@domain.example.`)
	f.Check(len([]rune(in.Secret)) <= MaxADPassword, "secret", "The password is at most 256 characters.")
	f.Check(!strings.ContainsAny(in.Secret, "\r\n"), "secret", "The password is one line.")
	if err := f.Err(); err != nil {
		return nil, err
	}
	if err := checkSecret(KindADAccount, in.Secret); err != nil {
		return nil, err
	}
	key, err := s.OrgCredentialKey(ctx, org)
	if err != nil {
		return nil, err
	}
	cur, err := s.adAccountAt(ctx, org, site)
	if err != nil {
		return nil, err
	}
	x := &Credential{ID: uuid.New(), OrganizationID: org, SiteID: site}
	action := ActionCredentialCreate
	if cur != nil {
		x.ID, action = cur.ID, ActionCredentialUpdate
	}
	enc, ct, err := sealSecret(key, org, x.ID, in.Secret)
	if err != nil {
		return nil, err
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if cur == nil {
			_, err := tx.Exec(ctx, `INSERT INTO credentials (id, organization_id, site_id, name, kind, username, created_by, updated_by, secret_set_at)
				VALUES ($1, $2, $3, $4, $5, $6, $7, $7, now())`, x.ID, org, site, adAccountName, KindADAccount, in.Username, c.Actor.Label)
			if database.IsUniqueViolation(err) {
				return apperr.Conflict("ad_account_changed", "The account was just set by someone else. Look again, then change it.")
			}
			if err != nil {
				return err
			}
			if err := writeCredentialTerms(ctx, tx, x, adAccountName); err != nil {
				return err
			}
		} else if _, err := tx.Exec(ctx, `UPDATE credentials SET username = $2, updated_by = $3, secret_set_at = now() WHERE id = $1`,
			x.ID, in.Username, c.Actor.Label); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO credential_secrets (credential_id, organization_id, key_id, enc, ciphertext) VALUES ($1, $2, $3, $4, $5)
			ON CONFLICT (credential_id) DO UPDATE SET key_id = EXCLUDED.key_id, enc = EXCLUDED.enc, ciphertext = EXCLUDED.ciphertext, set_at = now()`,
			x.ID, org, key.ID, enc, ct); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, credentialEvent(c, action, x, map[string]any{"kind": KindADAccount, "secretReplaced": true}))
	})
	if err != nil {
		return nil, err
	}
	return s.ADAccountCardOf(ctx, c, kind, id)
}

// RemoveADAccount removes a level's account. A site without its own uses the
// organization's again.
func (s *Service) RemoveADAccount(ctx context.Context, c access.Caller, kind string, id uuid.UUID) error {
	org, site, err := s.manageADLevel(ctx, c, kind, id)
	if err != nil {
		return err
	}
	cur, err := s.adAccountAt(ctx, org, site)
	if err != nil {
		return err
	}
	if cur == nil {
		return apperr.NotFound()
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `DELETE FROM credentials WHERE id = $1 AND kind = $2`, cur.ID, KindADAccount); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, credentialEvent(c, ActionCredentialDelete, cur, map[string]any{"kind": KindADAccount}))
	})
}

// ADAccountForDevice says which account applies to a computer, for the screens
// that act with it: Active Directory, Windows Backup and the Hyper-V install.
// The caller needs one of those rights at the computer's site; the account's
// name is shown to them, since the directory records it against what they do.
func (s *Service) ADAccountForDevice(ctx context.Context, c access.Caller, device uuid.UUID) (*ADAccountUse, error) {
	var org, site uuid.UUID
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, site_id FROM devices WHERE id = $1`, device).Scan(&org, &site)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	where := rbac.Site(org, site)
	if err := c.Require(rbac.PermDeviceView, where); err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermADView, where) && !c.Can(rbac.PermADHelpdesk, where) && !c.Can(rbac.PermBackupManage, where) && !c.Can(rbac.PermHyperVManage, where) {
		return nil, apperr.Forbidden()
	}
	x, err := s.ADAccountFor(ctx, org, &site)
	if err != nil || x == nil {
		return &ADAccountUse{}, err
	}
	out := &ADAccountUse{Applies: true, Username: x.Username, Level: "organization", Ready: s.ks != nil && s.ready(ctx) == nil}
	if x.SiteID != nil {
		out.Level = "site"
	}
	return out, nil
}
