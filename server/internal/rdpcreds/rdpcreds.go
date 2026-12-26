// Package rdpcreds stores the RDP credentials people choose to save for a
// device (ADR-0079). The password is sealed with the server's secrets key,
// bound to its row, device, scope and person; no call returns it. The only
// reader is OpenForSession, which the remote gateway calls to write the
// credential into the first message of an RDP session, so the browser never
// holds the password and MeshCentral never stores one.
package rdpcreds

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
)

// Scopes of a credential: one person's own (the default), or the shared one
// of a device (ADR-0079 slice 4), which an organization administrator must have
// turned on.
const (
	ScopeUser   = "user"
	ScopeDevice = "device"
)

// unusedAfter is how long a shared credential may go unused before the list
// flags it (ADR-0079 section 7). It is flagged, never deleted.
const unusedAfter = 180 * 24 * time.Hour

// Limits on what a credential holds.
const (
	maxLabel    = 100
	maxDomain   = 255
	maxUsername = 255
	maxPassword = 1024
)

// Audit actions (ADR-0007, ADR-0079 section 6).
const (
	ActionCreated   = "rdp_credential.created"
	ActionReplaced  = "rdp_credential.replaced"
	ActionDeleted   = "rdp_credential.deleted"
	ActionUsed      = "rdp_credential.used"
	ActionUseDenied = "rdp_credential.use_denied"
	ActionPurged    = "rdp_credential.purged"
	// ActionDefaultChanged records which saved account of a level was made its default (ADR-0126).
	ActionDefaultChanged = "rdp_credential.default_changed"
	// ActionSharedEnabled and ActionSharedDisabled record an organization
	// administrator's switch of the shared level.
	ActionSharedEnabled  = "rdp_credential.shared_enabled"
	ActionSharedDisabled = "rdp_credential.shared_disabled"
	// ActionResealed records saved passwords sealed again under the primary
	// key after the secrets key was rotated; it counts them and names none.
	ActionResealed = "rdp_credential.resealed"
)

// Credential is what the API shows of a saved credential: never the password.
type Credential struct {
	ID         uuid.UUID  `json:"id"`
	DeviceID   uuid.UUID  `json:"deviceId"`
	Scope      string     `json:"scope"`
	Label      string     `json:"label"`
	Domain     string     `json:"domain"`
	Username   string     `json:"username"`
	CreatedAt  time.Time  `json:"createdAt"`
	LastUsedAt *time.Time `json:"lastUsedAt"`
	// AllowedForVMConsole says a Hyper-V host's console may use it (ADR-0104); a credential is never reused for a
	// console unless it is marked.
	AllowedForVMConsole bool `json:"allowedForVmConsole"`
	// Unused says a shared credential has not been used for 180 days (never,
	// for 180 days since it was saved): it is flagged for its managers to
	// delete, not deleted.
	Unused bool `json:"unused,omitempty"`
}

// SaveInput is a credential to save or replace. Password is the caller's
// byte slice; Save zeroes it. Scope is ScopeUser (or empty) for the caller's
// own credential and ScopeDevice for the device's shared one.
type SaveInput struct {
	Scope    string
	Label    string
	Domain   string
	Username string
	Password []byte
}

// Service saves, lists, deletes and opens credentials.
type Service struct {
	db        *database.DB
	audit     *audit.Logger
	sealer    *secrets.Sealer
	principal func(ctx context.Context, userID uuid.UUID) (*rbac.Principal, error)
	now       func() time.Time
}

// New builds the service. principal resolves a user's permissions for the
// gateway, which holds a session and no request (auth.Service.LoadPrincipal).
func New(db *database.DB, log *audit.Logger, sealer *secrets.Sealer, principal func(context.Context, uuid.UUID) (*rbac.Principal, error)) *Service {
	return &Service{db: db, audit: log, sealer: sealer, principal: principal, now: time.Now}
}

// associatedData binds a sealed password to its row, device, scope and
// person. The person is the user's UUID for the personal scope and "-" for
// the device scope, whose column is NULL.
func associatedData(id, device uuid.UUID, scope string, user *uuid.UUID) []byte {
	u := "-"
	if user != nil {
		u = user.String()
	}
	return []byte("rdp-credential:" + id.String() + ":" + device.String() + ":" + scope + ":" + u)
}

type deviceRow struct {
	id, org, site uuid.UUID
	name          string
	platform      string
}

// device finds a device the caller may see and may open remote desktop on.
func (s *Service) device(ctx context.Context, c access.Caller, id uuid.UUID) (*deviceRow, error) {
	if c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	var d deviceRow
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id, organization_id, site_id, name, platform FROM devices WHERE id = $1`, id).
			Scan(&d.id, &d.org, &d.site, &d.name, &d.platform)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	site := rbac.Site(d.org, d.site)
	if !c.Can(rbac.PermDeviceView, site) {
		return nil, apperr.NotFound()
	}
	return &d, nil
}

func (s *Service) requireSave(c access.Caller, d *deviceRow) error {
	site := rbac.Site(d.org, d.site)
	if err := c.Require(rbac.PermRemoteDesktop, site); err != nil {
		return err
	}
	if err := c.Require(rbac.PermRDPCredentialsSave, site); err != nil {
		return err
	}
	if !devscope.Allowed(d.org) {
		return apperr.Forbidden()
	}
	if d.platform != "windows" {
		return apperr.Invalid("device", "Saved RDP credentials are offered for Windows computers only.")
	}
	return nil
}

// requireShared is requireSave for the shared level: the permission that
// manages it, and the organization's switch.
func (s *Service) requireShared(ctx context.Context, c access.Caller, d *deviceRow) error {
	site := rbac.Site(d.org, d.site)
	if err := c.Require(rbac.PermRemoteDesktop, site); err != nil {
		return err
	}
	if err := c.Require(rbac.PermRDPCredentialsManageShared, site); err != nil {
		return err
	}
	if !devscope.Allowed(d.org) {
		return apperr.Forbidden()
	}
	if d.platform != "windows" {
		return apperr.Invalid("device", "Saved RDP credentials are offered for Windows computers only.")
	}
	on, err := s.SharedEnabled(ctx, d.org)
	if err != nil {
		return err
	}
	if !on {
		return apperr.Invalid("scope", "Shared credentials are turned off for this organization. An organization administrator turns them on in the organization's settings.")
	}
	return nil
}

// SharedEnabled says whether the shared level is on for an organization. It is
// off until an organization administrator turns it on.
func (s *Service) SharedEnabled(ctx context.Context, org uuid.UUID) (bool, error) {
	on := false
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `SELECT shared_enabled FROM rdp_org_settings WHERE organization_id = $1`, org).Scan(&on)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	})
	return on, err
}

// SharedSetting is SharedEnabled for a person who may see the organization.
func (s *Service) SharedSetting(ctx context.Context, c access.Caller, org uuid.UUID) (bool, error) {
	if !c.Can(rbac.PermOrgView, rbac.Org(org)) {
		return false, apperr.NotFound()
	}
	return s.SharedEnabled(ctx, org)
}

// SetShared turns the shared level on or off for an organization. The caller
// must manage the organization (an organization administrator) and has passed
// step-up (the API's job). Turning it off keeps the shared credentials and
// stops their use at once; turning it on again brings them back.
func (s *Service) SetShared(ctx context.Context, c access.Caller, org uuid.UUID, enabled bool) error {
	if c.Principal == nil {
		return apperr.Forbidden()
	}
	if err := c.Require(rbac.PermOrgManage, rbac.Org(org)); err != nil {
		return err
	}
	action := ActionSharedDisabled
	if enabled {
		action = ActionSharedEnabled
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var name string
		err := tx.QueryRow(ctx, `SELECT name FROM organizations WHERE id = $1`, org).Scan(&name)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO rdp_org_settings (organization_id, shared_enabled, updated_by) VALUES ($1, $2, $3)
			ON CONFLICT (organization_id) DO UPDATE SET shared_enabled = EXCLUDED.shared_enabled, updated_by = EXCLUDED.updated_by, updated_at = now()`,
			org, enabled, c.Principal.UserID); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: c.Actor, Action: action, OrganizationID: org, TargetType: "organization", TargetID: org.String(),
			Outcome: audit.Success, Details: map[string]any{"organization": name},
		})
	})
}

// Capabilities says what the caller may do with a device's saved credentials,
// for the console to offer only what works. Nothing in it is a secret.
type Capabilities struct {
	// SharedEnabled is the organization's switch.
	SharedEnabled bool `json:"sharedEnabled"`
	// CanManageShared: the caller may save, replace and delete the shared one.
	CanManageShared bool `json:"canManageShared"`
	// CanUseShared: the caller may start a session with it.
	CanUseShared bool `json:"canUseShared"`
}

// Capabilities returns the caller's rights on a device's saved credentials.
func (s *Service) Capabilities(ctx context.Context, c access.Caller, deviceID uuid.UUID) (Capabilities, error) {
	d, err := s.device(ctx, c, deviceID)
	if err != nil {
		return Capabilities{}, err
	}
	on, err := s.SharedEnabled(ctx, d.org)
	if err != nil {
		return Capabilities{}, err
	}
	site := rbac.Site(d.org, d.site)
	ok := on && d.platform == "windows" && devscope.Allowed(d.org) && c.Can(rbac.PermRemoteDesktop, site)
	return Capabilities{
		SharedEnabled:   on,
		CanManageShared: ok && c.Can(rbac.PermRDPCredentialsManageShared, site),
		CanUseShared:    ok && (c.Can(rbac.PermRDPCredentialsUse, site) || c.Can(rbac.PermRDPCredentialsManageShared, site)),
	}, nil
}

func (in *SaveInput) validate() error { return in.validateFields(true) }

// validateFields is validate; without withPassword the password is left out, for an edit that keeps the saved one.
func (in *SaveInput) validateFields(withPassword bool) error {
	f := apperr.Fields{}
	f.Check(len(in.Label) <= maxLabel && utf8.ValidString(in.Label), "label", "Use at most 100 characters.")
	f.Check(len(in.Domain) <= maxDomain && utf8.ValidString(in.Domain), "domain", "Use at most 255 characters.")
	f.Check(in.Username != "" && len(in.Username) <= maxUsername && utf8.ValidString(in.Username), "username", "Enter a user name of at most 255 characters.")
	ok := len(in.Password) > 0 && len(in.Password) <= maxPassword && utf8.Valid(in.Password)
	for _, b := range in.Password {
		ok = ok && b != 0
	}
	f.Check(ok || !withPassword, "password", "Enter the password (at most 1024 characters).")
	return f.Err()
}

// Save saves the caller's own credential for a device, or replaces the one
// they saved (the password is the only thing a replacement must repeat). The
// caller has already passed step-up (the API's job). In.Password is zeroed.
func (s *Service) Save(ctx context.Context, c access.Caller, deviceID uuid.UUID, in SaveInput) (*Credential, error) {
	defer clear(in.Password)
	d, err := s.device(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	scope := in.Scope
	switch scope {
	case "", ScopeUser:
		scope = ScopeUser
		err = s.requireSave(c, d)
	case ScopeDevice:
		err = s.requireShared(ctx, c, d)
	default:
		return nil, apperr.Invalid("scope", "Choose a personal or a shared credential.")
	}
	if err != nil {
		s.denied(ctx, c, d, "save", err)
		return nil, err
	}
	if err := in.validate(); err != nil {
		return nil, err
	}
	if in.Label == "" {
		in.Label = in.Username
	}
	// The personal scope belongs to the caller; the shared one to nobody.
	var owner *uuid.UUID
	if scope == ScopeUser {
		u := c.Principal.UserID
		owner = &u
	}
	var out Credential
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		id, replaced := uuid.New(), false
		err := tx.QueryRow(ctx, `SELECT id FROM device_rdp_credentials WHERE device_id = $1 AND scope = $2 AND user_id IS NOT DISTINCT FROM $3 FOR UPDATE`,
			d.id, scope, owner).Scan(&id)
		switch {
		case err == nil:
			replaced = true
		case !errors.Is(err, pgx.ErrNoRows):
			return err
		}
		sealed, err := s.sealer.Seal(in.Password, associatedData(id, d.id, scope, owner))
		if err != nil {
			return fmt.Errorf("rdpcreds: sealing: %w", err)
		}
		const cols = `id, device_id, scope, label, domain, username, created_at, last_used_at`
		if replaced {
			err = tx.QueryRow(ctx, `UPDATE device_rdp_credentials SET label = $2, domain = $3, username = $4, sealed_password = $5,
					updated_at = now(), rotated_at = now() WHERE id = $1 RETURNING `+cols,
				id, in.Label, in.Domain, in.Username, sealed).
				Scan(&out.ID, &out.DeviceID, &out.Scope, &out.Label, &out.Domain, &out.Username, &out.CreatedAt, &out.LastUsedAt)
		} else {
			err = tx.QueryRow(ctx, `INSERT INTO device_rdp_credentials (id, device_id, organization_id, scope, user_id, label, domain, username, sealed_password, created_by)
					VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10) RETURNING `+cols,
				id, d.id, d.org, scope, owner, in.Label, in.Domain, in.Username, sealed, c.Principal.UserID).
				Scan(&out.ID, &out.DeviceID, &out.Scope, &out.Label, &out.Domain, &out.Username, &out.CreatedAt, &out.LastUsedAt)
		}
		if err != nil {
			return err
		}
		action := ActionCreated
		if replaced {
			action = ActionReplaced
		}
		return s.audit.Write(ctx, tx, s.event(c.Actor, d, action, audit.Success, &out, nil))
	})
	if err != nil {
		return nil, err
	}
	return &out, nil
}

// List returns the credentials the caller may choose for a device, without
// passwords: their own, and the device's shared one where the organization has
// it on and the caller may use it.
func (s *Service) List(ctx context.Context, c access.Caller, deviceID uuid.UUID) ([]Credential, error) {
	d, err := s.device(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermRemoteDesktop, rbac.Site(d.org, d.site)) || !devscope.Allowed(d.org) || d.platform != "windows" {
		return []Credential{}, nil
	}
	caps, err := s.Capabilities(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	out := []Credential{}
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id, device_id, scope, label, domain, username, created_at, last_used_at, allowed_for_vm_console
			FROM device_rdp_credentials WHERE device_id = $1 AND (scope = 'user' AND user_id = $2 OR scope = 'device' AND $3) ORDER BY scope DESC, label, id`,
			d.id, c.Principal.UserID, caps.CanUseShared)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var cr Credential
			if err := rows.Scan(&cr.ID, &cr.DeviceID, &cr.Scope, &cr.Label, &cr.Domain, &cr.Username, &cr.CreatedAt, &cr.LastUsedAt, &cr.AllowedForVMConsole); err != nil {
				return err
			}
			if cr.Scope == ScopeDevice {
				last := cr.CreatedAt
				if cr.LastUsedAt != nil {
					last = *cr.LastUsedAt
				}
				cr.Unused = s.now().Sub(last) >= unusedAfter
			}
			out = append(out, cr)
		}
		return rows.Err()
	})
	return out, err
}

// Delete removes the caller's own credential, or the device's shared one for
// a person who manages it. The caller has passed step-up.
func (s *Service) Delete(ctx context.Context, c access.Caller, deviceID, id uuid.UUID) error {
	d, err := s.device(ctx, c, deviceID)
	if err != nil {
		return err
	}
	var scope string
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT scope FROM device_rdp_credentials WHERE id = $1 AND device_id = $2`, id, d.id).Scan(&scope)
	})
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		scope = ScopeUser // the delete below finds nothing of the caller's and says so
	case err != nil:
		return err
	}
	if scope == ScopeDevice {
		// The switch being off does not stop a manager from removing what is there.
		err = c.Require(rbac.PermRDPCredentialsManageShared, rbac.Site(d.org, d.site))
		if err == nil {
			err = c.Require(rbac.PermRemoteDesktop, rbac.Site(d.org, d.site))
		}
	} else {
		err = s.requireSave(c, d)
	}
	if err != nil {
		s.denied(ctx, c, d, "delete", err)
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var cr Credential
		err := tx.QueryRow(ctx, `DELETE FROM device_rdp_credentials WHERE id = $1 AND device_id = $2 AND (scope = 'device' OR user_id = $3)
			RETURNING id, device_id, scope, label, domain, username, created_at, last_used_at`, id, d.id, c.Principal.UserID).
			Scan(&cr.ID, &cr.DeviceID, &cr.Scope, &cr.Label, &cr.Domain, &cr.Username, &cr.CreatedAt, &cr.LastUsedAt)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, s.event(c.Actor, d, ActionDeleted, audit.Success, &cr, nil))
	})
}

func (s *Service) event(actor audit.Actor, d *deviceRow, action string, outcome audit.Outcome, cr *Credential, extra map[string]any) audit.Event {
	details := map[string]any{"device": d.name}
	if cr != nil {
		details["credentialId"] = cr.ID.String()
		details["scope"] = cr.Scope
		details["label"] = cr.Label
		details["username"] = cr.Username
		details["domain"] = cr.Domain
	}
	for k, v := range extra {
		details[k] = v
	}
	return audit.Event{
		Actor: actor, Action: action, OrganizationID: d.org, SiteID: d.site, DeviceID: d.id,
		TargetType: "device", TargetID: d.id.String(), Outcome: outcome, Details: details,
	}
}

// denied records a refused save or delete. A failed audit write is not a
// reason to change the answer.
func (s *Service) denied(ctx context.Context, c access.Caller, d *deviceRow, what string, why error) {
	_ = s.audit.Record(ctx, s.event(c.Actor, d, ActionUseDenied, audit.Denied, nil, map[string]any{"attempt": what, "reason": why.Error()}))
}

// Use is a request to open a credential for an RDP session. Every field comes
// from the relay's authenticated grant except CredentialID.
type Use struct {
	CredentialID uuid.UUID
	Session      uuid.UUID
	Grant        uuid.UUID
	User         uuid.UUID
	Organization uuid.UUID
	Site         uuid.UUID
	Device       uuid.UUID
	ClientIP     string
}

// Opened is an opened credential. The caller zeroes Password.
type Opened struct {
	Domain   string
	Username string
	Password []byte
}

// OpenForSession opens a credential for the session that asks, after
// checking that it is the person's own, on the device the grant is for, that
// the person is active and still holds remote desktop, that the
// organization is in the dev scope and that the session stepped up within
// the last auth.StepUpWindow. Every refusal and every use is audited.
func (s *Service) OpenForSession(ctx context.Context, u Use) (*Opened, error) {
	return s.open(ctx, u, nil)
}

// open is OpenForSession and, with hv set, the open of a Hyper-V session (hyperv.go): the same checks, and for a console
// the credential must be marked allowed for VM consoles.
func (s *Service) open(ctx context.Context, u Use, hv *HypervUse) (*Opened, error) {
	var (
		cr        Credential
		orgID     uuid.UUID
		owner     *uuid.UUID
		sealed    string
		devName   string
		consoleOK bool
	)
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT c.id, c.device_id, c.organization_id, c.scope, c.user_id, c.label, c.domain, c.username, c.sealed_password, d.name, c.allowed_for_vm_console
			FROM device_rdp_credentials c JOIN devices d ON d.id = c.device_id WHERE c.id = $1`, u.CredentialID).
			Scan(&cr.ID, &cr.DeviceID, &orgID, &cr.Scope, &owner, &cr.Label, &cr.Domain, &cr.Username, &sealed, &devName, &consoleOK)
	})
	d := &deviceRow{id: u.Device, org: u.Organization, site: u.Site, name: devName}
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		// Not a device's own credential: an account of its group, site or organization (accounts.go) or none.
		return s.openAccount(ctx, u, hv)
	case err != nil:
		return nil, err
	}
	var reason string
	switch {
	case cr.DeviceID != u.Device || orgID != u.Organization:
		reason = "credential is for another device"
	case cr.Scope == ScopeUser && (owner == nil || *owner != u.User):
		reason = "credential belongs to another person"
	case !devscope.Allowed(orgID):
		reason = "organization is outside the dev scope"
	case hv != nil && hv.Purpose == PurposeConsole && !consoleOK:
		reason = "credential is not allowed for virtual machine consoles"
	}
	if reason == "" && cr.Scope == ScopeDevice {
		on, err := s.SharedEnabled(ctx, orgID)
		if err != nil {
			return nil, err
		}
		if !on {
			reason = "shared credentials are turned off for the organization"
		}
	}
	if reason != "" {
		return nil, s.refuse(ctx, u, d, &cr, reason, hv)
	}
	if reason, err = s.mayUse(ctx, u, cr.Scope); err != nil {
		return nil, err
	}
	if reason != "" {
		return nil, s.refuse(ctx, u, d, &cr, reason, hv)
	}
	pw, err := s.sealer.Open(sealed, associatedData(cr.ID, cr.DeviceID, cr.Scope, owner))
	if err != nil {
		return nil, s.refuse(ctx, u, d, &cr, "credential cannot be opened", hv)
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE device_rdp_credentials SET last_used_at = now() WHERE id = $1`, cr.ID); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, s.event(s.actor(u, ""), d, ActionUsed, audit.Success, &cr, hv.extra(map[string]any{
			"grantId": u.Grant.String(), "sessionId": u.Session.String(), "clientAddress": u.ClientIP,
		})))
	})
	if err != nil {
		clear(pw)
		return nil, err
	}
	return &Opened{Domain: cr.Domain, Username: cr.Username, Password: pw}, nil
}

// mayUse checks the person and the session: it returns why not, or "".
func (s *Service) mayUse(ctx context.Context, u Use, scope string) (string, error) {
	var status string
	var steppedUp *time.Time
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT u.status, s.stepped_up_at FROM sessions s JOIN users u ON u.id = s.user_id
			WHERE s.id = $1 AND u.id = $2 AND s.revoked_at IS NULL AND s.expires_at > now() AND s.idle_expires_at > now()`, u.Session, u.User).Scan(&status, &steppedUp)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return "session is not the person's, or has ended", nil
	}
	if err != nil {
		return "", err
	}
	if status != "active" {
		return "person is not active", nil
	}
	p, err := s.principal(ctx, u.User)
	if err != nil {
		return "", err
	}
	if !p.Can(rbac.PermRemoteDesktop, rbac.Site(u.Organization, u.Site)) {
		return "person no longer holds remote desktop", nil
	}
	if scope == ScopeDevice && !p.Can(rbac.PermRDPCredentialsUse, rbac.Site(u.Organization, u.Site)) &&
		!p.Can(rbac.PermRDPCredentialsManageShared, rbac.Site(u.Organization, u.Site)) {
		return "person may not use shared credentials", nil
	}
	now := s.now()
	if steppedUp == nil || steppedUp.After(now) || now.Sub(*steppedUp) >= auth.StepUpWindow {
		return "step-up is required", nil
	}
	return "", nil
}

// ErrRefused is what a refused use answers; the audit row says why.
var ErrRefused = errors.New("saved RDP credential refused")

func (s *Service) actor(u Use, label string) audit.Actor {
	a := audit.Actor{Type: audit.ActorUser, ID: u.User, Label: label}
	if ip, err := netip.ParseAddr(u.ClientIP); err == nil {
		a.SourceIP = ip
	}
	return a
}

// refuse audits a refused use and returns ErrRefused.
func (s *Service) refuse(ctx context.Context, u Use, d *deviceRow, cr *Credential, reason string, hv *HypervUse) error {
	extra := hv.extra(map[string]any{"reason": reason, "grantId": u.Grant.String(), "sessionId": u.Session.String(), "clientAddress": u.ClientIP,
		"requestedCredentialId": u.CredentialID.String()})
	ev := s.event(s.actor(u, ""), d, ActionUseDenied, audit.Denied, cr, extra)
	if err := s.audit.Record(ctx, ev); err != nil {
		return fmt.Errorf("%w: %s (audit failed: %w)", ErrRefused, reason, err)
	}
	return fmt.Errorf("%w: %s", ErrRefused, reason)
}

// PurgeDevice deletes every credential saved for a device in tx and audits
// each one (ADR-0079 section 7), for a move between organizations. A device
// removal deletes them through the foreign key.
func PurgeDevice(ctx context.Context, tx pgx.Tx, log *audit.Logger, actor audit.Actor, deviceID, org, site uuid.UUID, deviceName, reason string) error {
	rows, err := tx.Query(ctx, `DELETE FROM device_rdp_credentials WHERE device_id = $1 RETURNING id, scope, label, domain, username`, deviceID)
	if err != nil {
		return err
	}
	var purged []Credential
	for rows.Next() {
		cr := Credential{DeviceID: deviceID}
		if err := rows.Scan(&cr.ID, &cr.Scope, &cr.Label, &cr.Domain, &cr.Username); err != nil {
			rows.Close()
			return err
		}
		purged = append(purged, cr)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	for i := range purged {
		cr := &purged[i]
		err := log.Write(ctx, tx, audit.Event{
			Actor: actor, Action: ActionPurged, OrganizationID: org, SiteID: site, DeviceID: deviceID,
			TargetType: "device", TargetID: deviceID.String(), Outcome: audit.Success,
			Details: map[string]any{"device": deviceName, "credentialId": cr.ID.String(), "scope": cr.Scope, "label": cr.Label,
				"username": cr.Username, "domain": cr.Domain, "reason": reason},
		})
		if err != nil {
			return err
		}
	}
	return nil
}
