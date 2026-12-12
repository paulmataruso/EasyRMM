package ntpfleet

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Audit actions.
const (
	AuditPolicyCreate = "ntp.policy_create"
	AuditPolicyUpdate = "ntp.policy_update"
	AuditPolicyDelete = "ntp.policy_delete"
	AuditApply        = "ntp.apply"
	AuditRead         = "ntp.read"
)

// MaxPolicies bounds the policies of one organization.
const MaxPolicies = 500

// Policy is what an organization, site, group or device wants for its clocks.
type Policy struct {
	ID             uuid.UUID  `json:"id"`
	Scope          string     `json:"scope"`
	OrganizationID uuid.UUID  `json:"organizationId"`
	SiteID         *uuid.UUID `json:"siteId"`
	GroupID        *uuid.UUID `json:"groupId"`
	DeviceID       *uuid.UUID `json:"deviceId"`
	// TargetName names the organization, site, group or device.
	TargetName      string    `json:"targetName"`
	NTPServers      string    `json:"ntpServers"`
	WindowsTimezone string    `json:"windowsTimezone"`
	LinuxTimezone   string    `json:"linuxTimezone"`
	AllowDomain     bool      `json:"allowDomain"`
	Enabled         bool      `json:"enabled"`
	UpdatedBy       string    `json:"updatedBy"`
	CreatedAt       time.Time `json:"createdAt"`
	UpdatedAt       time.Time `json:"updatedAt"`
	CanEdit         bool      `json:"canEdit"`
}

// PolicyInput is a policy to make or change. Scope and TargetID name what it covers and cannot change later.
type PolicyInput struct {
	Scope           string    `json:"scope"`
	TargetID        uuid.UUID `json:"targetId"`
	NTPServers      string    `json:"ntpServers"`
	WindowsTimezone string    `json:"windowsTimezone"`
	LinuxTimezone   string    `json:"linuxTimezone"`
	AllowDomain     bool      `json:"allowDomain"`
	Enabled         *bool     `json:"enabled"`
}

func (in *PolicyInput) validate() error {
	f := apperr.Fields{}
	list, ok := Servers(in.NTPServers)
	f.Check(ok, "ntpServers", "Give up to 8 host names or addresses, separated by spaces.")
	in.NTPServers = strings.Join(list, " ")
	in.WindowsTimezone = strings.TrimSpace(in.WindowsTimezone)
	in.LinuxTimezone = strings.TrimSpace(in.LinuxTimezone)
	f.Check(in.WindowsTimezone == "" || ValidWindowsZone(in.WindowsTimezone), "windowsTimezone", "That is not a Windows time zone ID (such as Eastern Standard Time).")
	f.Check(in.LinuxTimezone == "" || ValidLinuxZone(in.LinuxTimezone), "linuxTimezone", "That is not a time zone name (such as America/New_York).")
	f.Check(in.NTPServers != "" || in.WindowsTimezone != "" || in.LinuxTimezone != "", "ntpServers", "Set the time servers, a time zone, or both.")
	f.Check(in.AllowDomain == false || in.NTPServers != "", "allowDomain", "Confirming a manual source needs time servers.")
	switch in.Scope {
	case ScopeOrganization, ScopeSite, ScopeGroup, ScopeDevice:
	default:
		f["scope"] = "Choose organization, site, group or device."
	}
	return f.Err()
}

// target is what a policy covers, resolved.
type target struct {
	org, site     uuid.UUID
	group, device *uuid.UUID
	name          string
}

func (s *Service) resolve(ctx context.Context, tx pgx.Tx, scope string, id uuid.UUID) (target, error) {
	var t target
	var err error
	switch scope {
	case ScopeOrganization:
		t.org = id
		err = tx.QueryRow(ctx, `SELECT name FROM organizations WHERE id = $1`, id).Scan(&t.name)
	case ScopeSite:
		t.site = id
		err = tx.QueryRow(ctx, `SELECT organization_id, name FROM sites WHERE id = $1`, id).Scan(&t.org, &t.name)
	case ScopeGroup:
		t.group = &id
		err = tx.QueryRow(ctx, `SELECT organization_id, site_id, name FROM device_groups WHERE id = $1`, id).Scan(&t.org, &t.site, &t.name)
	case ScopeDevice:
		t.device = &id
		err = tx.QueryRow(ctx, `SELECT organization_id, site_id, name FROM devices WHERE id = $1`, id).Scan(&t.org, &t.site, &t.name)
	}
	if errors.Is(err, pgx.ErrNoRows) {
		return t, apperr.NotFound()
	}
	return t, err
}

func (t target) resource(scope string) rbac.Resource {
	if scope == ScopeOrganization {
		return rbac.Org(t.org)
	}
	return rbac.Site(t.org, t.site)
}

func nilIfZero(id uuid.UUID) *uuid.UUID {
	if id == uuid.Nil {
		return nil
	}
	return &id
}

const policyColumns = `p.id, p.scope, p.organization_id, p.site_id, p.group_id, p.device_id,
	coalesce(o.name, '') AS org_name, coalesce(s.name, ''), coalesce(g.name, ''), coalesce(d.name, ''),
	p.ntp_servers, p.windows_timezone, p.linux_timezone, p.allow_domain, p.enabled, p.updated_by, p.created_at, p.updated_at`

const policyFrom = ` FROM ntp_policies p JOIN organizations o ON o.id = p.organization_id
	LEFT JOIN sites s ON s.id = p.site_id LEFT JOIN device_groups g ON g.id = p.group_id LEFT JOIN devices d ON d.id = p.device_id`

func scanPolicy(row pgx.Row, c access.Caller) (*Policy, error) {
	var p Policy
	var org, site, group, dev string
	if err := row.Scan(&p.ID, &p.Scope, &p.OrganizationID, &p.SiteID, &p.GroupID, &p.DeviceID, &org, &site, &group, &dev,
		&p.NTPServers, &p.WindowsTimezone, &p.LinuxTimezone, &p.AllowDomain, &p.Enabled, &p.UpdatedBy, &p.CreatedAt, &p.UpdatedAt); err != nil {
		return nil, err
	}
	switch p.Scope {
	case ScopeOrganization:
		p.TargetName = org
	case ScopeSite:
		p.TargetName = site
	case ScopeGroup:
		p.TargetName = group
	default:
		p.TargetName = dev
	}
	p.CanEdit = c.Can(rbac.PermDeviceConfigure, targetOf(p).resource(p.Scope))
	return &p, nil
}

func targetOf(p Policy) target {
	t := target{org: p.OrganizationID}
	if p.SiteID != nil {
		t.site = *p.SiteID
	}
	return t
}

// ListPolicies lists the policies of an organization the caller can see, the broadest first.
func (s *Service) ListPolicies(ctx context.Context, c access.Caller, org uuid.UUID) ([]Policy, error) {
	if !c.CanInOrg(rbac.PermDeviceView, org) {
		return nil, apperr.NotFound()
	}
	out := []Policy{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+policyColumns+policyFrom+` WHERE p.organization_id = $1
			ORDER BY CASE p.scope WHEN 'organization' THEN 1 WHEN 'site' THEN 2 WHEN 'group' THEN 3 ELSE 4 END, lower(coalesce(s.name, g.name, d.name, '')), p.id LIMIT $2`, org, MaxPolicies)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			p, err := scanPolicy(rows, c)
			if err != nil {
				return err
			}
			// What covers a whole organization is for everyone in it to see; the rest only for those who see its site.
			if p.Scope != ScopeOrganization && !c.Can(rbac.PermDeviceView, targetOf(*p).resource(p.Scope)) {
				continue
			}
			out = append(out, *p)
		}
		return rows.Err()
	})
	return out, err
}

func (s *Service) getPolicy(ctx context.Context, tx pgx.Tx, c access.Caller, id uuid.UUID) (*Policy, error) {
	p, err := scanPolicy(tx.QueryRow(ctx, `SELECT `+policyColumns+policyFrom+` WHERE p.id = $1`, id), c)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return p, err
}

// CreatePolicy makes a policy for an organization, site, group or device. It needs device.configure there. A second
// policy for the same target is refused.
func (s *Service) CreatePolicy(ctx context.Context, c access.Caller, in PolicyInput) (*Policy, error) {
	if err := in.validate(); err != nil {
		return nil, err
	}
	var out *Policy
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		t, err := s.resolve(ctx, tx, in.Scope, in.TargetID)
		if err != nil {
			return err
		}
		if err := s.need(c, t, in.Scope); err != nil {
			return err
		}
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM ntp_policies WHERE organization_id = $1`, t.org).Scan(&n); err != nil {
			return err
		}
		if n >= MaxPolicies {
			return apperr.Conflict("too_many_policies", "This organization has as many time policies as it may.")
		}
		enabled := in.Enabled == nil || *in.Enabled
		var site *uuid.UUID
		if in.Scope != ScopeOrganization {
			site = nilIfZero(t.site)
		}
		id := uuid.New()
		_, err = tx.Exec(ctx, `INSERT INTO ntp_policies (id, scope, organization_id, site_id, group_id, device_id, ntp_servers, windows_timezone, linux_timezone, allow_domain, enabled, updated_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12)`,
			id, in.Scope, t.org, site, t.group, t.device, in.NTPServers, in.WindowsTimezone, in.LinuxTimezone, in.AllowDomain, enabled, c.Actor.Label)
		if database.IsUniqueViolation(err) {
			return apperr.Conflict("policy_exists", "This "+in.Scope+" already has a time policy. Change that one.")
		}
		if err != nil {
			return err
		}
		if err := s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: AuditPolicyCreate, Outcome: audit.Success, OrganizationID: t.org, SiteID: t.site,
			TargetType: "ntp_policy", TargetID: id.String(), Details: policyDetails(in.Scope, t.name, in, enabled)}); err != nil {
			return err
		}
		out, err = s.getPolicy(ctx, tx, c, id)
		return err
	})
	return out, err
}

func policyDetails(scope, name string, in PolicyInput, enabled bool) map[string]any {
	return map[string]any{"scope": scope, "target": name, "ntpServers": in.NTPServers, "windowsTimezone": in.WindowsTimezone,
		"linuxTimezone": in.LinuxTimezone, "allowDomain": in.AllowDomain, "enabled": enabled}
}

func (s *Service) need(c access.Caller, t target, scope string) error {
	if c.Can(rbac.PermDeviceConfigure, t.resource(scope)) {
		return nil
	}
	if c.Can(rbac.PermDeviceView, t.resource(scope)) {
		return apperr.Forbidden()
	}
	return apperr.NotFound()
}

// UpdatePolicy changes what a policy asks for and whether it is on; its target stays.
func (s *Service) UpdatePolicy(ctx context.Context, c access.Caller, id uuid.UUID, in PolicyInput) (*Policy, error) {
	var out *Policy
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		cur, err := s.getPolicy(ctx, tx, c, id)
		if err != nil {
			return err
		}
		if err := s.need(c, targetOf(*cur), cur.Scope); err != nil {
			return err
		}
		in.Scope = cur.Scope
		if err := in.validate(); err != nil {
			return err
		}
		enabled := cur.Enabled
		if in.Enabled != nil {
			enabled = *in.Enabled
		}
		if _, err := tx.Exec(ctx, `UPDATE ntp_policies SET ntp_servers = $2, windows_timezone = $3, linux_timezone = $4, allow_domain = $5, enabled = $6,
				updated_by = $7, updated_at = now() WHERE id = $1`, id, in.NTPServers, in.WindowsTimezone, in.LinuxTimezone, in.AllowDomain, enabled, c.Actor.Label); err != nil {
			return err
		}
		// A changed policy starts the sweep's count again: what failed before may work now.
		if _, err := tx.Exec(ctx, `UPDATE ntp_device_state SET apply_attempts = 0
			WHERE apply_attempts > 0 AND device_id IN (SELECT id FROM devices WHERE organization_id = $1)`, cur.OrganizationID); err != nil {
			return err
		}
		if err := s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: AuditPolicyUpdate, Outcome: audit.Success, OrganizationID: cur.OrganizationID,
			SiteID: targetOf(*cur).site, TargetType: "ntp_policy", TargetID: id.String(), Details: policyDetails(cur.Scope, cur.TargetName, in, enabled)}); err != nil {
			return err
		}
		out, err = s.getPolicy(ctx, tx, c, id)
		return err
	})
	return out, err
}

// DeletePolicy removes a policy. The computers it covered keep their settings; nothing changes them back.
func (s *Service) DeletePolicy(ctx context.Context, c access.Caller, id uuid.UUID) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		cur, err := s.getPolicy(ctx, tx, c, id)
		if err != nil {
			return err
		}
		if err := s.need(c, targetOf(*cur), cur.Scope); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM ntp_policies WHERE id = $1`, id); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: AuditPolicyDelete, Outcome: audit.Success, OrganizationID: cur.OrganizationID,
			SiteID: targetOf(*cur).site, TargetType: "ntp_policy", TargetID: id.String(),
			Details: map[string]any{"scope": cur.Scope, "target": cur.TargetName}})
	})
}
