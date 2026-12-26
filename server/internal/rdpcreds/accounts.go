package rdpcreds

// Saved accounts above a device: an organization, a site or a device group keeps accounts for each purpose, one of them
// the default (ADR-0126), and every computer below it can sign in with them. A device's own credentials stay in
// device_rdp_credentials (rdpcreds.go); Resolve walks both stores in order, device, group, site, organization, and the
// lowest level's default comes first. Passwords are sealed, audited and used exactly as device credentials are (ADR-0079).

import (
	"context"
	"errors"
	"fmt"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The levels an account can be kept at, from the lowest.
const (
	LevelDevice       = "device"
	LevelGroup        = "group"
	LevelSite         = "site"
	LevelOrganization = "organization"
)

// What an account signs in to: a Hyper-V host (a VM console) or a guest or Windows computer (remote desktop).
const (
	AccountHost  = "host"
	AccountGuest = "guest"
)

// ScopeShared is the shared scope of an account above a device (a device's shared credential is ScopeDevice).
const ScopeShared = "shared"

// PurposeOf is the account purpose a Hyper-V session kind uses: a console signs in to the host, a guest session to the guest.
func PurposeOf(sessionPurpose string) string {
	if sessionPurpose == PurposeConsole {
		return AccountHost
	}
	return AccountGuest
}

// Target is where an account is kept: a level and the ID of the organization, site or group.
type Target struct {
	Level string
	ID    uuid.UUID
}

// Account is what the API shows of a saved account above a device: never the password.
type Account struct {
	ID         uuid.UUID `json:"id"`
	Level      string    `json:"level"`
	TargetID   uuid.UUID `json:"targetId"`
	TargetName string    `json:"targetName"`
	Purpose    string    `json:"purpose"`
	Scope      string    `json:"scope"`
	Label      string    `json:"label"`
	Domain     string    `json:"domain"`
	Username   string    `json:"username"`
	// IsDefault: of the accounts in its slot (this level, purpose, scope and person), the one used when nobody chooses.
	IsDefault  bool       `json:"isDefault"`
	CreatedAt  time.Time  `json:"createdAt"`
	LastUsedAt *time.Time `json:"lastUsedAt"`
	Unused     bool       `json:"unused,omitempty"`
}

type targetRow struct {
	level string
	id    uuid.UUID
	org   uuid.UUID
	site  uuid.UUID // zero for an organization
	name  string
}

func (t *targetRow) resource() rbac.Resource {
	if t.level == LevelOrganization {
		return rbac.Org(t.org)
	}
	return rbac.Site(t.org, t.site)
}

// target finds the organization, site or group a caller may see.
func (s *Service) target(ctx context.Context, c access.Caller, t Target) (*targetRow, error) {
	if c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	r := targetRow{level: t.Level, id: t.ID}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		switch t.Level {
		case LevelOrganization:
			r.org = t.ID
			return tx.QueryRow(ctx, `SELECT name FROM organizations WHERE id = $1`, t.ID).Scan(&r.name)
		case LevelSite:
			return tx.QueryRow(ctx, `SELECT organization_id, id, name FROM sites WHERE id = $1`, t.ID).Scan(&r.org, &r.site, &r.name)
		case LevelGroup:
			return tx.QueryRow(ctx, `SELECT organization_id, site_id, name FROM device_groups WHERE id = $1`, t.ID).Scan(&r.org, &r.site, &r.name)
		}
		return apperr.Invalid("level", "Choose an organization, a site or a group.")
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermDeviceView, r.resource()) {
		return nil, apperr.NotFound()
	}
	return &r, nil
}

func validPurpose(p string) bool { return p == AccountHost || p == AccountGuest }

func accountAD(id uuid.UUID, level string, target uuid.UUID, purpose, scope string, user *uuid.UUID) []byte {
	u := "-"
	if user != nil {
		u = user.String()
	}
	return []byte("saved-account:" + id.String() + ":" + level + ":" + target.String() + ":" + purpose + ":" + scope + ":" + u)
}

// levelAllowed is the check of every save, replace and delete at a level: the caller's permission for the scope, remote
// desktop, the dev scope, and for a shared account the organization's switch (which a delete does not need).
func (s *Service) levelAllowed(ctx context.Context, c access.Caller, t *targetRow, scope string, needSwitch bool) error {
	res := t.resource()
	if err := c.Require(rbac.PermRemoteDesktop, res); err != nil {
		return err
	}
	perm := rbac.PermRDPCredentialsSave
	if scope == ScopeShared {
		perm = rbac.PermRDPCredentialsManageShared
	}
	if err := c.Require(perm, res); err != nil {
		return err
	}
	if !devscope.Allowed(t.org) {
		return apperr.Forbidden()
	}
	if scope == ScopeShared && needSwitch {
		on, err := s.SharedEnabled(ctx, t.org)
		if err != nil {
			return err
		}
		if !on {
			return apperr.Invalid("scope", "Shared credentials are turned off for this organization. An organization administrator turns them on in the organization's settings.")
		}
	}
	return nil
}

func (s *Service) accountEvent(actor audit.Actor, t *targetRow, action string, outcome audit.Outcome, a *Account, extra map[string]any) audit.Event {
	details := map[string]any{"level": t.level, "target": t.name}
	if a != nil {
		details["credentialId"] = a.ID.String()
		details["scope"] = a.Scope
		details["purpose"] = a.Purpose
		details["label"] = a.Label
		details["username"] = a.Username
		details["domain"] = a.Domain
	}
	for k, v := range extra {
		details[k] = v
	}
	ev := audit.Event{Actor: actor, Action: action, OrganizationID: t.org, TargetType: t.level, TargetID: t.id.String(), Outcome: outcome, Details: details}
	if t.level != LevelOrganization {
		ev.SiteID = t.site
	}
	return ev
}

const accountCols = `id, level, coalesce(group_id, site_id, organization_id), purpose, scope, label, domain, username, is_default, created_at, last_used_at`

func scanAccount(row pgx.Row, a *Account) error {
	return row.Scan(&a.ID, &a.Level, &a.TargetID, &a.Purpose, &a.Scope, &a.Label, &a.Domain, &a.Username, &a.IsDefault, &a.CreatedAt, &a.LastUsedAt)
}

// slot is where accounts compete for one default and must differ in label: a level target, a purpose, a scope and, for a
// personal account, the person.
type slot struct {
	target         uuid.UUID
	purpose, scope string
	owner          *uuid.UUID
}

const slotWhere = `coalesce(group_id, site_id, organization_id) = $1 AND purpose = $2 AND scope = $3 AND user_id IS NOT DISTINCT FROM $4`

func (l slot) args(more ...any) []any {
	return append([]any{l.target, l.purpose, l.scope, l.owner}, more...)
}

// lock holds a slot until the transaction ends, so two people saving at once cannot both make a default or take one label.
func (l slot) lock(ctx context.Context, tx pgx.Tx) error {
	owner := "-"
	if l.owner != nil {
		owner = l.owner.String()
	}
	_, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, "saved-account:"+l.target.String()+":"+l.purpose+":"+l.scope+":"+owner)
	return err
}

// labelFree refuses a label another account of the slot already has.
func (l slot) labelFree(ctx context.Context, tx pgx.Tx, label string, self uuid.UUID) error {
	var taken bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM saved_accounts WHERE `+slotWhere+` AND lower(label) = lower($5) AND id <> $6)`,
		l.args(label, self)...).Scan(&taken); err != nil {
		return err
	}
	if taken {
		return apperr.Invalid("label", "An account with this label is already saved here. Give this one another label.")
	}
	return nil
}

// labelFrom is the label an account gets when none is typed: its user name, cut to the longest label.
func labelFrom(label, username string) string {
	if label != "" {
		return label
	}
	for len(username) > maxLabel {
		_, n := utf8.DecodeLastRuneInString(username)
		username = username[:len(username)-n]
	}
	return username
}

// SaveAccount adds an account at a level: the caller's own, or with Scope ScopeShared (or ScopeDevice, as the device
// routes write it) the level's shared one. The first of its slot is the default. The caller has passed step-up.
// In.Password is zeroed.
func (s *Service) SaveAccount(ctx context.Context, c access.Caller, t Target, purpose string, in SaveInput) (*Account, error) {
	defer clear(in.Password)
	tr, err := s.target(ctx, c, t)
	if err != nil {
		return nil, err
	}
	if !validPurpose(purpose) {
		return nil, apperr.Invalid("purpose", "Choose an account for a Hyper-V host or for the computers.")
	}
	scope := in.Scope
	switch scope {
	case "", ScopeUser:
		scope = ScopeUser
	case ScopeShared, ScopeDevice:
		scope = ScopeShared
	default:
		return nil, apperr.Invalid("scope", "Choose a personal or a shared account.")
	}
	if err := s.levelAllowed(ctx, c, tr, scope, true); err != nil {
		s.accountDenied(ctx, c, tr, "save", err)
		return nil, err
	}
	if err := in.validate(); err != nil {
		return nil, err
	}
	in.Label = labelFrom(in.Label, in.Username)
	l := slot{target: tr.id, purpose: purpose, scope: scope}
	if scope == ScopeUser {
		u := c.Principal.UserID
		l.owner = &u
	}
	var out Account
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := l.lock(ctx, tx); err != nil {
			return err
		}
		id := uuid.New()
		if err := l.labelFree(ctx, tx, in.Label, id); err != nil {
			return err
		}
		sealed, err := s.sealer.Seal(in.Password, accountAD(id, tr.level, tr.id, purpose, scope, l.owner))
		if err != nil {
			return fmt.Errorf("rdpcreds: sealing: %w", err)
		}
		var site, group *uuid.UUID
		switch tr.level {
		case LevelSite:
			site = &tr.site
		case LevelGroup:
			site, group = &tr.site, &tr.id
		}
		var first bool
		if err := tx.QueryRow(ctx, `SELECT NOT EXISTS (SELECT 1 FROM saved_accounts WHERE `+slotWhere+` AND is_default)`, l.args()...).Scan(&first); err != nil {
			return err
		}
		if err := scanAccount(tx.QueryRow(ctx, `INSERT INTO saved_accounts (id, organization_id, site_id, group_id, level, purpose, scope, user_id, label, domain, username, sealed_password, created_by, is_default)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14) RETURNING `+accountCols,
			id, tr.org, site, group, tr.level, purpose, scope, l.owner, in.Label, in.Domain, in.Username, sealed, c.Principal.UserID, first), &out); err != nil {
			return err
		}
		out.TargetName = tr.name
		return s.audit.Write(ctx, tx, s.accountEvent(c.Actor, tr, ActionCreated, audit.Success, &out, nil))
	})
	if err != nil {
		return nil, err
	}
	return &out, nil
}

// manageAccount finds an account the caller may change: their own, or a level's shared one for a person who manages it.
// needSwitch also asks that the organization has shared accounts on.
func (s *Service) manageAccount(ctx context.Context, c access.Caller, id uuid.UUID, what string, needSwitch bool) (*targetRow, slot, error) {
	var level string
	var l slot
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT level, coalesce(group_id, site_id, organization_id), purpose, scope, user_id FROM saved_accounts WHERE id = $1`, id).
			Scan(&level, &l.target, &l.purpose, &l.scope, &l.owner)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, l, apperr.NotFound()
	}
	if err != nil {
		return nil, l, err
	}
	tr, err := s.target(ctx, c, Target{Level: level, ID: l.target})
	if err != nil {
		return nil, l, err
	}
	if l.scope == ScopeUser && (l.owner == nil || *l.owner != c.Principal.UserID) {
		return nil, l, apperr.NotFound() // another person's account is not there for this caller
	}
	if err := s.levelAllowed(ctx, c, tr, l.scope, needSwitch); err != nil {
		s.accountDenied(ctx, c, tr, what, err)
		return nil, l, err
	}
	return tr, l, nil
}

// UpdateAccount changes an account's label, domain and user name, and its password when one is sent; an empty password
// keeps the saved one. Its level, purpose and scope do not change. The caller has passed step-up. In.Password is zeroed.
func (s *Service) UpdateAccount(ctx context.Context, c access.Caller, id uuid.UUID, in SaveInput) (*Account, error) {
	defer clear(in.Password)
	tr, l, err := s.manageAccount(ctx, c, id, "save", true)
	if err != nil {
		return nil, err
	}
	keep := len(in.Password) == 0
	if err := in.validateFields(!keep); err != nil {
		return nil, err
	}
	in.Label = labelFrom(in.Label, in.Username)
	var sealed *string
	if !keep {
		v, err := s.sealer.Seal(in.Password, accountAD(id, tr.level, tr.id, l.purpose, l.scope, l.owner))
		if err != nil {
			return nil, fmt.Errorf("rdpcreds: sealing: %w", err)
		}
		sealed = &v
	}
	var out Account
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := l.lock(ctx, tx); err != nil {
			return err
		}
		if err := l.labelFree(ctx, tx, in.Label, id); err != nil {
			return err
		}
		err := scanAccount(tx.QueryRow(ctx, `UPDATE saved_accounts SET label = $2, domain = $3, username = $4, sealed_password = coalesce($5, sealed_password),
			updated_at = now(), rotated_at = CASE WHEN $5::text IS NULL THEN rotated_at ELSE now() END WHERE id = $1 RETURNING `+accountCols,
			id, in.Label, in.Domain, in.Username, sealed), &out)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		out.TargetName = tr.name
		return s.audit.Write(ctx, tx, s.accountEvent(c.Actor, tr, ActionReplaced, audit.Success, &out, map[string]any{"passwordChanged": !keep}))
	})
	if err != nil {
		return nil, err
	}
	return &out, nil
}

// SetDefaultAccount makes an account the default of its slot. The caller has passed step-up.
func (s *Service) SetDefaultAccount(ctx context.Context, c access.Caller, id uuid.UUID) (*Account, error) {
	tr, l, err := s.manageAccount(ctx, c, id, "set default", true)
	if err != nil {
		return nil, err
	}
	var out Account
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := l.lock(ctx, tx); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE saved_accounts SET is_default = false, updated_at = now() WHERE `+slotWhere+` AND is_default AND id <> $5`, l.args(id)...); err != nil {
			return err
		}
		err := scanAccount(tx.QueryRow(ctx, `UPDATE saved_accounts SET is_default = true, updated_at = now() WHERE id = $1 RETURNING `+accountCols, id), &out)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		out.TargetName = tr.name
		return s.audit.Write(ctx, tx, s.accountEvent(c.Actor, tr, ActionDefaultChanged, audit.Success, &out, nil))
	})
	if err != nil {
		return nil, err
	}
	return &out, nil
}

// LevelCaps says what the caller may do with the accounts at a level, for the editor to offer only what works.
type LevelCaps struct {
	SharedEnabled   bool `json:"sharedEnabled"`
	CanSave         bool `json:"canSave"`
	CanManageShared bool `json:"canManageShared"`
	CanUseShared    bool `json:"canUseShared"`
}

func (s *Service) levelCaps(ctx context.Context, c access.Caller, t *targetRow) (LevelCaps, error) {
	on, err := s.SharedEnabled(ctx, t.org)
	if err != nil {
		return LevelCaps{}, err
	}
	res := t.resource()
	ok := devscope.Allowed(t.org) && c.Can(rbac.PermRemoteDesktop, res)
	manage := ok && c.Can(rbac.PermRDPCredentialsManageShared, res)
	return LevelCaps{
		SharedEnabled:   on,
		CanSave:         ok && c.Can(rbac.PermRDPCredentialsSave, res),
		CanManageShared: on && manage,
		CanUseShared:    on && ok && (manage || c.Can(rbac.PermRDPCredentialsUse, res)),
	}, nil
}

// ListAccounts returns the accounts the caller may choose at a level, without passwords: their own, and the shared ones
// where the organization has the level on and the caller may use them.
func (s *Service) ListAccounts(ctx context.Context, c access.Caller, t Target) ([]Account, LevelCaps, error) {
	tr, err := s.target(ctx, c, t)
	if err != nil {
		return nil, LevelCaps{}, err
	}
	caps, err := s.levelCaps(ctx, c, tr)
	if err != nil {
		return nil, LevelCaps{}, err
	}
	out := []Account{}
	if !devscope.Allowed(tr.org) || !c.Can(rbac.PermRemoteDesktop, tr.resource()) {
		return out, caps, nil
	}
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+accountCols+` FROM saved_accounts WHERE coalesce(group_id, site_id, organization_id) = $1
			AND (scope = 'user' AND user_id = $2 OR scope = 'shared' AND $3) ORDER BY purpose, scope DESC, is_default DESC, lower(label), id`, tr.id, c.Principal.UserID, caps.CanUseShared)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var a Account
			if err := scanAccount(rows, &a); err != nil {
				return err
			}
			a.TargetName = tr.name
			if a.Scope == ScopeShared {
				last := a.CreatedAt
				if a.LastUsedAt != nil {
					last = *a.LastUsedAt
				}
				a.Unused = s.now().Sub(last) >= unusedAfter
			}
			out = append(out, a)
		}
		return rows.Err()
	})
	return out, caps, err
}

// DeleteAccount removes the caller's own account, or a level's shared one for a person who manages it. When it was the
// default, the oldest that remains in its slot becomes it. The caller has passed step-up. The switch being off does not
// stop a manager from removing what is there.
func (s *Service) DeleteAccount(ctx context.Context, c access.Caller, id uuid.UUID) error {
	tr, l, err := s.manageAccount(ctx, c, id, "delete", false)
	if err != nil {
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := l.lock(ctx, tx); err != nil {
			return err
		}
		var a Account
		err := scanAccount(tx.QueryRow(ctx, `DELETE FROM saved_accounts WHERE id = $1 RETURNING `+accountCols, id), &a)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		extra := map[string]any{}
		if a.IsDefault {
			var next uuid.UUID
			err := tx.QueryRow(ctx, `UPDATE saved_accounts SET is_default = true, updated_at = now() WHERE id =
				(SELECT id FROM saved_accounts WHERE `+slotWhere+` ORDER BY created_at, id LIMIT 1) RETURNING id`, l.args()...).Scan(&next)
			switch {
			case err == nil:
				extra["newDefaultId"] = next.String()
			case !errors.Is(err, pgx.ErrNoRows):
				return err
			}
		}
		return s.audit.Write(ctx, tx, s.accountEvent(c.Actor, tr, ActionDeleted, audit.Success, &a, extra))
	})
}

func (s *Service) accountDenied(ctx context.Context, c access.Caller, t *targetRow, what string, why error) {
	_ = s.audit.Record(ctx, s.accountEvent(c.Actor, t, ActionUseDenied, audit.Denied, nil, map[string]any{"attempt": what, "reason": why.Error()}))
}

// Candidate is one account that could sign in to a computer, in the order Resolve found it.
type Candidate struct {
	ID uuid.UUID `json:"id"`
	// Level is where it is kept; LevelName names the device, group, site or organization, for "inherited from".
	Level     string `json:"level"`
	LevelName string `json:"levelName"`
	Scope     string `json:"scope"`
	Purpose   string `json:"purpose"`
	Label     string `json:"label"`
	Domain    string `json:"domain"`
	Username  string `json:"username"`
	// IsDefault: the default of its slot at its level. A device's own credential is the only one of its slot and is not marked.
	IsDefault bool `json:"isDefault,omitempty"`
}

// Resolve lists, in the order they win, the accounts that can sign in to a computer for a purpose (AccountHost or
// AccountGuest): the device's own, then its group's, its site's and its organization's; at each level the caller's own
// accounts, then the shared ones, each with its default first. All that apply are returned: the first is the one a session
// uses when nobody chooses. It reads nothing secret, and shows only accounts the caller may use.
func (s *Service) Resolve(ctx context.Context, c access.Caller, deviceID uuid.UUID, purpose string) ([]Candidate, error) {
	if !validPurpose(purpose) {
		return nil, apperr.Invalid("purpose", "Choose an account for a Hyper-V host or for the computers.")
	}
	d, err := s.device(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	out := []Candidate{}
	if !c.Can(rbac.PermRemoteDesktop, rbac.Site(d.org, d.site)) || !devscope.Allowed(d.org) {
		return out, nil
	}
	list, err := s.List(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	for _, cr := range list {
		if purpose == AccountHost && !cr.AllowedForVMConsole {
			continue
		}
		out = append(out, Candidate{ID: cr.ID, Level: LevelDevice, LevelName: d.name, Scope: cr.Scope, Purpose: purpose, Label: cr.Label, Domain: cr.Domain, Username: cr.Username})
	}
	var group *uuid.UUID
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT device_group_id FROM devices WHERE id = $1`, deviceID).Scan(&group)
	})
	if err != nil {
		return nil, err
	}
	var levels []Target
	if group != nil {
		levels = append(levels, Target{LevelGroup, *group})
	}
	levels = append(levels, Target{LevelSite, d.site}, Target{LevelOrganization, d.org})
	for _, t := range levels {
		accts, _, err := s.ListAccounts(ctx, c, t)
		if err != nil {
			if ae, ok := apperr.As(err); ok && ae.Kind == apperr.KindNotFound {
				continue // a level the caller cannot see holds nothing they may use here
			}
			return nil, err
		}
		for _, a := range accts {
			if a.Purpose == purpose {
				out = append(out, Candidate{ID: a.ID, Level: a.Level, LevelName: a.TargetName, Scope: a.Scope, Purpose: purpose, Label: a.Label, Domain: a.Domain, Username: a.Username, IsDefault: a.IsDefault})
			}
		}
	}
	return out, nil
}

// openAccount is open for an account above a device. The account must be kept at a level the computer is under, for the
// purpose of the session, and the same checks as a device credential apply.
func (s *Service) openAccount(ctx context.Context, u Use, hv *HypervUse) (*Opened, error) {
	var (
		a       Account
		org     uuid.UUID
		site    *uuid.UUID
		group   *uuid.UUID
		owner   *uuid.UUID
		sealed  string
		devName string
		devGrp  *uuid.UUID
	)
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, `SELECT organization_id, site_id, group_id, user_id, sealed_password, `+accountCols+` FROM saved_accounts WHERE id = $1`, u.CredentialID).
			Scan(&org, &site, &group, &owner, &sealed, &a.ID, &a.Level, &a.TargetID, &a.Purpose, &a.Scope, &a.Label, &a.Domain, &a.Username, &a.IsDefault, &a.CreatedAt, &a.LastUsedAt); err != nil {
			return err
		}
		return tx.QueryRow(ctx, `SELECT name, device_group_id FROM devices WHERE id = $1`, u.Device).Scan(&devName, &devGrp)
	})
	d := &deviceRow{id: u.Device, org: u.Organization, site: u.Site, name: devName}
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		return nil, s.refuse(ctx, u, d, nil, "no such credential", hv)
	case err != nil:
		return nil, err
	}
	cr := &Credential{ID: a.ID, DeviceID: u.Device, Scope: a.Scope, Label: a.Label, Domain: a.Domain, Username: a.Username}
	want := AccountGuest
	if hv != nil {
		want = PurposeOf(hv.Purpose)
	}
	var reason string
	switch {
	case org != u.Organization:
		reason = "credential is for another organization"
	case a.Level == LevelSite && (site == nil || *site != u.Site):
		reason = "credential is for another site"
	case a.Level == LevelGroup && (group == nil || devGrp == nil || *group != *devGrp):
		reason = "credential is for another group"
	case a.Scope == ScopeUser && (owner == nil || *owner != u.User):
		reason = "credential belongs to another person"
	case !devscope.Allowed(org):
		reason = "organization is outside the dev scope"
	case a.Purpose != want:
		reason = "credential is not for this kind of session"
	}
	if reason == "" && a.Scope == ScopeShared {
		on, err := s.SharedEnabled(ctx, org)
		if err != nil {
			return nil, err
		}
		if !on {
			reason = "shared credentials are turned off for the organization"
		}
	}
	if reason != "" {
		return nil, s.refuse(ctx, u, d, cr, reason, hv)
	}
	// An account's shared scope is checked as a device's shared credential is.
	mayScope := a.Scope
	if mayScope == ScopeShared {
		mayScope = ScopeDevice
	}
	if reason, err = s.mayUse(ctx, u, mayScope); err != nil {
		return nil, err
	}
	if reason != "" {
		return nil, s.refuse(ctx, u, d, cr, reason, hv)
	}
	pw, err := s.sealer.Open(sealed, accountAD(a.ID, a.Level, a.TargetID, a.Purpose, a.Scope, owner))
	if err != nil {
		return nil, s.refuse(ctx, u, d, cr, "credential cannot be opened", hv)
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE saved_accounts SET last_used_at = now() WHERE id = $1`, a.ID); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, s.event(s.actor(u, ""), d, ActionUsed, audit.Success, cr, hv.extra(map[string]any{
			"grantId": u.Grant.String(), "sessionId": u.Session.String(), "clientAddress": u.ClientIP,
			"level": a.Level, "accountPurpose": a.Purpose,
		})))
	})
	if err != nil {
		clear(pw)
		return nil, err
	}
	return &Opened{Domain: a.Domain, Username: a.Username, Password: pw}, nil
}
