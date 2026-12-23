package software

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Device statuses for a policy.
const (
	// StatusCompliant: nothing to do.
	StatusCompliant = "compliant"
	// StatusPending: applying the policy would change the device.
	StatusPending = "pending"
	// StatusUnknown: an update to the newest version, which the inventory
	// cannot tell is needed; applying runs it and the package manager decides.
	StatusUnknown = "unknown"
	// StatusDisabled: the policy or its catalog entry is turned off.
	StatusDisabled = "disabled"
)

// Policy is a rule about one catalog entry in one scope.
type Policy struct {
	ID             uuid.UUID  `json:"id"`
	OrganizationID uuid.UUID  `json:"organizationId"`
	CatalogEntryID uuid.UUID  `json:"catalogEntryId"`
	EntryName      string     `json:"entryName"`
	Identifier     string     `json:"identifier"`
	Source         string     `json:"source"`
	EntryEnabled   bool       `json:"entryEnabled"`
	Scope          string     `json:"scope"`
	SiteID         *uuid.UUID `json:"siteId"`
	SiteName       string     `json:"siteName"`
	GroupID        *uuid.UUID `json:"groupId"`
	GroupName      string     `json:"groupName"`
	Action         string     `json:"action"`
	Enabled        bool       `json:"enabled"`
	// AutoInstall installs the package on a computer of the scope when it
	// checks in and lacks it (autoinstall.go).
	AutoInstall   bool       `json:"autoInstall"`
	LastAppliedAt *time.Time `json:"lastAppliedAt"`
	// LastAppliedDevices is how many devices the last apply created jobs for.
	LastAppliedDevices *int      `json:"lastAppliedDevices"`
	CreatedAt          time.Time `json:"createdAt"`
	UpdatedAt          time.Time `json:"updatedAt"`

	versionConstraint string
	// fileSize, sha256 and installerType are a private entry's file.
	fileSize      int64
	sha256        string
	installerType string
	// detectKind is a private entry's device-side detection rule, empty when
	// the inventory answers (ADR-0119).
	detectKind string
	// office is an Office entry's saved choice.
	office *office.Request
}

// source is what the policy's catalog source means for a job. A private
// package runs on the platform its installer type is for.
func (p *Policy) source() source {
	if p.Source == SourcePrivate {
		return source{manager: jobs.ManagerPrivate, platform: jobs.PrivatePlatform(p.installerType)}
	}
	return sources[p.Source]
}

// evaluate is Evaluate for this policy's private or package-manager action.
// A private package with a device-side detection rule cannot be judged from
// the inventory: the job is sent and the agent decides (ADR-0119).
func (p *Policy) evaluate(action string, installed []Installed) Decision {
	if p.Source == SourcePrivate && p.detectKind != "" {
		verb := map[string]string{ActionInstall: jobs.ActionInstall, ActionRemove: jobs.ActionUninstall, ActionUpdate: jobs.ActionUpgrade}[action]
		return Decision{Status: StatusUnknown, Action: &jobs.Software{Action: verb, Manager: jobs.ManagerPrivate, Package: p.Identifier}}
	}
	return Evaluate(action, p.source().manager, p.Identifier, p.versionConstraint, installed)
}

// decorate gives a private package's action the file it installs.
func (p *Policy) decorate(sw jobs.Software) jobs.Software {
	if p.Source == SourcePrivate {
		sw.PackageID, sw.SHA256, sw.InstallerType, sw.Size = p.CatalogEntryID.String(), p.sha256, p.installerType, p.fileSize
	}
	return sw
}

func (p *Policy) resource() rbac.Resource {
	if p.SiteID != nil {
		return rbac.Site(p.OrganizationID, *p.SiteID)
	}
	return rbac.Org(p.OrganizationID)
}

// PolicyInput creates or replaces a policy.
type PolicyInput struct {
	CatalogEntryID uuid.UUID  `json:"catalogEntryId"`
	Scope          string     `json:"scope"`
	SiteID         *uuid.UUID `json:"siteId"`
	GroupID        *uuid.UUID `json:"groupId"`
	Action         string     `json:"action"`
	Enabled        *bool      `json:"enabled"`
	// AutoInstall turns on installing on check-in; it needs the install action.
	AutoInstall *bool `json:"autoInstall"`
}

func (in *PolicyInput) check() error {
	f := apperr.Fields{}
	f.Check(in.CatalogEntryID != uuid.Nil, "catalogEntryId", "Choose a catalog entry.")
	f.Check(slices.Contains([]string{ActionInstall, ActionRemove, ActionUpdate}, in.Action), "action", "Choose install, remove or update.")
	f.Check(in.AutoInstall == nil || !*in.AutoInstall || in.Action == ActionInstall, "autoInstall", "Install on check-in is only for the install action.")
	switch in.Scope {
	case ScopeOrg:
		in.SiteID, in.GroupID = nil, nil
	case ScopeSite:
		in.GroupID = nil
		f.Check(in.SiteID != nil && *in.SiteID != uuid.Nil, "siteId", "Choose a site.")
	case ScopeGroup:
		f.Check(in.SiteID != nil && *in.SiteID != uuid.Nil, "siteId", "Choose the group's site.")
		f.Check(in.GroupID != nil && *in.GroupID != uuid.Nil, "groupId", "Choose a device group.")
	default:
		f.Add("scope", "Choose organization, site or group.")
	}
	return f.Err()
}

const policyColumns = `p.id, p.organization_id, p.catalog_entry_id, c.name, c.identifier, c.source, c.enabled, c.version_constraint,
	coalesce(c.file_size, 0), coalesce(c.sha256, ''), coalesce(c.installer_type, ''), c.detect_kind, c.office_config,
	p.scope, p.site_id, coalesce(s.name, ''), p.group_id, coalesce(g.name, ''), p.action, p.enabled, p.auto_install,
	p.last_applied_at, p.last_applied_devices, p.created_at, p.updated_at`

const policyFrom = ` FROM software_policies p JOIN software_catalog c ON c.id = p.catalog_entry_id
	LEFT JOIN sites s ON s.id = p.site_id LEFT JOIN device_groups g ON g.id = p.group_id`

func scanPolicy(row pgx.Row) (*Policy, error) {
	var p Policy
	var cfg []byte
	err := row.Scan(&p.ID, &p.OrganizationID, &p.CatalogEntryID, &p.EntryName, &p.Identifier, &p.Source, &p.EntryEnabled, &p.versionConstraint, &p.fileSize, &p.sha256, &p.installerType, &p.detectKind, &cfg,
		&p.Scope, &p.SiteID, &p.SiteName, &p.GroupID, &p.GroupName, &p.Action, &p.Enabled, &p.AutoInstall,
		&p.LastAppliedAt, &p.LastAppliedDevices, &p.CreatedAt, &p.UpdatedAt)
	if err == nil && len(cfg) > 0 {
		var req office.Request
		if err = json.Unmarshal(cfg, &req); err == nil {
			p.office = &req
		}
	}
	return &p, err
}

func (s *Service) auditPolicy(ctx context.Context, tx pgx.Tx, c access.Caller, action string, p *Policy, extra map[string]any) error {
	d := map[string]any{"entry": p.EntryName, "identifier": p.Identifier, "source": p.Source, "scope": p.Scope,
		"policyAction": p.Action, "enabled": p.Enabled, "autoInstall": p.AutoInstall}
	for k, v := range extra {
		d[k] = v
	}
	e := audit.Event{Actor: c.Actor, Action: action, OrganizationID: p.OrganizationID, TargetType: "software_policy",
		TargetID: p.ID.String(), Outcome: audit.Success, Details: d}
	if p.SiteID != nil {
		e.SiteID = *p.SiteID
	}
	return s.audit.Write(ctx, tx, e)
}

func (s *Service) loadPolicy(ctx context.Context, tx pgx.Tx, id uuid.UUID, lock bool) (*Policy, error) {
	q := `SELECT ` + policyColumns + policyFrom + ` WHERE p.id = $1`
	if lock {
		q += ` FOR UPDATE OF p`
	}
	p, err := scanPolicy(tx.QueryRow(ctx, q, id))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return p, err
}

// entryOrg returns the organization of a catalog entry.
func entryOrg(ctx context.Context, tx pgx.Tx, id uuid.UUID) (uuid.UUID, error) {
	var org uuid.UUID
	err := tx.QueryRow(ctx, `SELECT organization_id FROM software_catalog WHERE id = $1`, id).Scan(&org)
	if errors.Is(err, pgx.ErrNoRows) {
		return uuid.Nil, apperr.Invalid("catalogEntryId", "That catalog entry does not exist.")
	}
	return org, err
}

func requirePolicy(c access.Caller, org uuid.UUID, site *uuid.UUID) error {
	if c.Principal == nil {
		return apperr.Forbidden()
	}
	res := rbac.Org(org)
	if site != nil {
		res = rbac.Site(org, *site)
	}
	return c.Require(rbac.PermSoftwareManage, res)
}

// CreatePolicy saves a policy for a catalog entry.
func (s *Service) CreatePolicy(ctx context.Context, c access.Caller, in PolicyInput) (*Policy, error) {
	if c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	if err := in.check(); err != nil {
		return nil, err
	}
	enabled := in.Enabled == nil || *in.Enabled
	var out *Policy
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		org, err := entryOrg(ctx, tx, in.CatalogEntryID)
		if err != nil {
			return err
		}
		if err := requirePolicy(c, org, in.SiteID); err != nil {
			return err
		}
		var id uuid.UUID
		err = tx.QueryRow(ctx, `INSERT INTO software_policies (organization_id, catalog_entry_id, scope, site_id, group_id, action, enabled, auto_install, created_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9) RETURNING id`,
			org, in.CatalogEntryID, in.Scope, in.SiteID, in.GroupID, in.Action, enabled, in.AutoInstall != nil && *in.AutoInstall, c.Actor.ID).Scan(&id)
		if err != nil {
			return scopeErr(err)
		}
		if out, err = s.loadPolicy(ctx, tx, id, false); err != nil {
			return err
		}
		return s.auditPolicy(ctx, tx, c, "software.policy.create", out, nil)
	})
	return out, err
}

// scopeErr turns a missing site or group into a validation error.
func scopeErr(err error) error {
	if database.IsForeignKeyViolation(err) {
		return apperr.Invalid("siteId", "That site or group does not exist in the catalog entry's organization.")
	}
	return duplicate(err)
}

// GetPolicy returns one policy the caller may manage.
func (s *Service) GetPolicy(ctx context.Context, c access.Caller, id uuid.UUID) (*Policy, error) {
	var out *Policy
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		p, err := s.loadPolicy(ctx, tx, id, false)
		if err != nil {
			return err
		}
		if !c.Can(rbac.PermSoftwareManage, p.resource()) {
			return apperr.NotFound()
		}
		out = p
		return nil
	})
	return out, err
}

// ListPolicies returns the policies the caller may manage, for one
// organization or (with uuid.Nil) every one.
func (s *Service) ListPolicies(ctx context.Context, c access.Caller, org uuid.UUID) ([]*Policy, error) {
	out := []*Policy{}
	if !c.CanAnywhere(rbac.PermSoftwareManage) {
		return out, nil
	}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+policyColumns+policyFrom+`
			WHERE ($1 = '00000000-0000-0000-0000-000000000000'::uuid OR p.organization_id = $1)
			ORDER BY lower(c.name), p.created_at, p.id LIMIT $2`, org, MaxListed)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			p, err := scanPolicy(rows)
			if err != nil {
				return err
			}
			if c.Can(rbac.PermSoftwareManage, p.resource()) {
				out = append(out, p)
			}
		}
		return rows.Err()
	})
	return out, err
}

// UpdatePolicy replaces a policy's settings; its entry must stay in the
// policy's organization.
func (s *Service) UpdatePolicy(ctx context.Context, c access.Caller, id uuid.UUID, in PolicyInput) (*Policy, error) {
	if err := in.check(); err != nil {
		return nil, err
	}
	var out *Policy
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		cur, err := s.loadPolicy(ctx, tx, id, true)
		if err != nil {
			return err
		}
		if err := requirePolicy(c, cur.OrganizationID, cur.SiteID); err != nil {
			return err
		}
		org, err := entryOrg(ctx, tx, in.CatalogEntryID)
		if err != nil {
			return err
		}
		if org != cur.OrganizationID {
			return apperr.Invalid("catalogEntryId", "That catalog entry belongs to another organization.")
		}
		if err := requirePolicy(c, org, in.SiteID); err != nil {
			return err
		}
		enabled := cur.Enabled
		if in.Enabled != nil {
			enabled = *in.Enabled
		}
		auto := cur.AutoInstall && in.Action == ActionInstall
		if in.AutoInstall != nil {
			auto = *in.AutoInstall
		}
		if _, err := tx.Exec(ctx, `UPDATE software_policies SET catalog_entry_id = $2, scope = $3, site_id = $4, group_id = $5,
			action = $6, enabled = $7, auto_install = $8 WHERE id = $1`, id, in.CatalogEntryID, in.Scope, in.SiteID, in.GroupID, in.Action, enabled, auto); err != nil {
			return scopeErr(err)
		}
		if out, err = s.loadPolicy(ctx, tx, id, false); err != nil {
			return err
		}
		return s.auditPolicy(ctx, tx, c, "software.policy.update", out, nil)
	})
	return out, err
}

// DeletePolicy removes a policy. Software it already installed stays.
func (s *Service) DeletePolicy(ctx context.Context, c access.Caller, id uuid.UUID) error {
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		cur, err := s.loadPolicy(ctx, tx, id, true)
		if err != nil {
			return err
		}
		if err := requirePolicy(c, cur.OrganizationID, cur.SiteID); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM software_policies WHERE id = $1`, id); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM auto_install_state WHERE kind = 'policy' AND ref_id = $1`, id); err != nil {
			return err
		}
		return s.auditPolicy(ctx, tx, c, "software.policy.delete", cur, nil)
	})
}

// Installed is one package a device reports.
type Installed struct {
	Name    string
	Version string
}

// Decision is what a policy asks of one device.
type Decision struct {
	// Action is the software action to run, nil when there is nothing to do.
	Action *jobs.Software
	Status string
}

// Evaluate decides what a policy's action means for a device, from the
// packages it reports. A package is installed when a reported name equals the
// catalog identifier, ignoring case; that is exact for dpkg and RPM names but
// cannot see a Windows program listed under its display name, so winget and
// Chocolatey installs are repeated (they succeed when the package is already
// there). An update needs the package to be installed; with a version
// constraint it installs that version when none reported matches.
func Evaluate(action, manager, identifier, constraint string, installed []Installed) Decision {
	var have []Installed
	for _, p := range installed {
		if strings.EqualFold(p.Name, identifier) {
			have = append(have, p)
		}
	}
	sw := func(a, version string) *jobs.Software {
		return &jobs.Software{Action: a, Manager: manager, Package: identifier, Version: version}
	}
	switch action {
	case ActionInstall:
		if len(have) > 0 {
			return Decision{Status: StatusCompliant}
		}
		return Decision{Action: sw(jobs.ActionInstall, constraint), Status: StatusPending}
	case ActionRemove:
		if len(have) == 0 {
			return Decision{Status: StatusCompliant}
		}
		return Decision{Action: sw(jobs.ActionUninstall, ""), Status: StatusPending}
	case ActionUpdate:
		switch {
		case len(have) == 0:
			return Decision{Status: StatusCompliant}
		case constraint == "":
			return Decision{Action: sw(jobs.ActionUpgrade, ""), Status: StatusUnknown}
		case slices.ContainsFunc(have, func(p Installed) bool { return p.Version == constraint }):
			return Decision{Status: StatusCompliant}
		default:
			return Decision{Action: sw(jobs.ActionInstall, constraint), Status: StatusPending}
		}
	}
	return Decision{Status: StatusCompliant}
}

// AppliedJob is a job an apply created.
type AppliedJob struct {
	JobID   uuid.UUID `json:"jobId"`
	Action  string    `json:"action"`
	Devices int       `json:"devices"`
}

// ApplyResult is what applying a policy did.
type ApplyResult struct {
	// Devices is how many devices got a job; Compliant how many in scope
	// needed nothing.
	Devices   int `json:"devices"`
	Compliant int `json:"compliant"`
	// Blocked is how many Office computers were left out because their last
	// unattended run was refused or is still going (see StatusBlocked).
	Blocked int          `json:"blocked"`
	Jobs    []AppliedJob `json:"jobs"`
}

// ApplyPolicy creates software jobs for the devices in the policy's scope
// that need its action, as the caller: every device needs software.manage
// for them, and devices that cannot take the action (another platform, no
// agent, a different package manager) are left out.
func (s *Service) ApplyPolicy(ctx context.Context, c access.Caller, id uuid.UUID) (*ApplyResult, error) {
	var p *Policy
	type dev struct {
		id        uuid.UUID
		org, site uuid.UUID
	}
	var devs []dev
	var have map[uuid.UUID][]Installed
	var present map[uuid.UUID]int
	var total int
	var blocked map[uuid.UUID]string
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		if p, err = s.loadPolicy(ctx, tx, id, false); err != nil {
			return err
		}
		if !c.Can(rbac.PermSoftwareManage, p.resource()) {
			return apperr.NotFound()
		}
		src := p.source()
		rows, err := tx.Query(ctx, `SELECT d.id, d.organization_id, d.site_id FROM devices d
			LEFT JOIN device_inventory i ON i.device_id = d.id
			WHERE d.organization_id = $1 AND ($2::uuid IS NULL OR d.site_id = $2) AND ($3::uuid IS NULL OR d.device_group_id = $3)
				AND d.platform = $4 AND d.agent_public_key IS NOT NULL AND NOT d.quick_assist
				AND ($5 = '' OR i.package_manager = $5)
			ORDER BY d.id`, p.OrganizationID, p.SiteID, p.GroupID, src.platform, src.inventory)
		if err != nil {
			return err
		}
		for rows.Next() {
			var d dev
			if err := rows.Scan(&d.id, &d.org, &d.site); err != nil {
				rows.Close()
				return err
			}
			if c.Can(rbac.PermSoftwareManage, rbac.Site(d.org, d.site)) {
				devs = append(devs, d)
			}
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		ids := make([]uuid.UUID, len(devs))
		for i, d := range devs {
			ids[i] = d.id
		}
		if p.Source == SourceOffice {
			if p.office == nil {
				return apperr.Conflict("software_office_config", "That Office package has no saved choices; open it and save it again.")
			}
			if present, total, err = officePresent(ctx, tx, ids, *p.office); err != nil {
				return err
			}
			blocked, err = officeBlocked(ctx, tx, ids, p.CatalogEntryID)
			return err
		}
		have, err = installedOf(ctx, tx, ids, p.Identifier)
		return err
	})
	if err != nil {
		return nil, err
	}
	if !p.Enabled || !p.EntryEnabled {
		return nil, apperr.Conflict("software_policy_disabled", "Turn the policy and its catalog entry on before applying it.")
	}
	// Software.Office is a pointer, so devices are grouped by the content of
	// the choice, not by the pointer.
	groups := map[groupKey][]uuid.UUID{}
	acts := map[groupKey]jobs.Software{}
	var order []groupKey
	res := &ApplyResult{Jobs: []AppliedJob{}}
	for _, d := range devs {
		var dec Decision
		if p.Source == SourceOffice {
			dec = EvaluateOffice(p.Action, *p.office, present[d.id], total)
			if dec.Action != nil && blocked[d.id] != "" {
				res.Blocked++
				continue
			}
			if dec.Action != nil {
				dec.Action.Office.Activation.SavedFrom = p.CatalogEntryID.String()
			}
		} else {
			dec = p.evaluate(p.Action, have[d.id])
		}
		if dec.Action == nil {
			res.Compliant++
			continue
		}
		act := p.decorate(*dec.Action)
		k := keyOf(act)
		if _, seen := groups[k]; !seen {
			order = append(order, k)
			acts[k] = act
		}
		groups[k] = append(groups[k], d.id)
	}
	for _, k := range order {
		sw := acts[k]
		// An Office policy runs unattended: the job refuses anything that
		// closes apps or removes other Office versions.
		job, err := s.jobs.CreateSoftwareJob(ctx, c, jobs.SoftwareInput{DeviceIDs: groups[k], Software: sw, Unattended: sw.Manager == jobs.ManagerOffice})
		if err != nil {
			return res, err
		}
		res.Jobs = append(res.Jobs, AppliedJob{JobID: job.ID, Action: sw.Action, Devices: len(groups[k])})
		res.Devices += len(groups[k])
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE software_policies SET last_applied_at = now(), last_applied_by = $2, last_applied_devices = $3
			WHERE id = $1`, id, c.Actor.ID, res.Devices); err != nil {
			return err
		}
		// Applying by hand starts the check-in engine's memory of this policy afresh.
		if _, err := tx.Exec(ctx, `DELETE FROM auto_install_state WHERE kind = 'policy' AND ref_id = $1`, id); err != nil {
			return err
		}
		out, err := s.loadPolicy(ctx, tx, id, false)
		if err != nil {
			return err
		}
		return s.auditPolicy(ctx, tx, c, "software.policy.apply", out, map[string]any{"devices": res.Devices, "compliant": res.Compliant, "jobs": len(res.Jobs), "blocked": res.Blocked})
	})
	return res, err
}

// installedOf returns, per device, the packages named like identifier.
func installedOf(ctx context.Context, tx pgx.Tx, ids []uuid.UUID, identifier string) (map[uuid.UUID][]Installed, error) {
	out := map[uuid.UUID][]Installed{}
	if len(ids) == 0 {
		return out, nil
	}
	rows, err := tx.Query(ctx, `SELECT device_id, name, version FROM device_software
		WHERE device_id = ANY ($1) AND lower(name) = lower($2)`, ids, identifier)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var in Installed
		if err := rows.Scan(&id, &in.Name, &in.Version); err != nil {
			return nil, err
		}
		out[id] = append(out[id], in)
	}
	return out, rows.Err()
}

// DevicePolicy is how one policy stands for one device.
type DevicePolicy struct {
	PolicyID      uuid.UUID  `json:"policyId"`
	EntryName     string     `json:"entryName"`
	Identifier    string     `json:"identifier"`
	Source        string     `json:"source"`
	Scope         string     `json:"scope"`
	Action        string     `json:"action"`
	Status        string     `json:"status"`
	LastAppliedAt *time.Time `json:"lastAppliedAt"`
	// Note says why a computer is blocked.
	Note string `json:"note,omitempty"`
}

// DevicePolicies lists the policies that cover a device and where the device
// stands against each, for the device's page. It needs software.view on the
// device.
func (s *Service) DevicePolicies(ctx context.Context, c access.Caller, deviceID uuid.UUID) ([]DevicePolicy, error) {
	out := []DevicePolicy{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var org, site uuid.UUID
		var group *uuid.UUID
		var platform, pm string
		err := tx.QueryRow(ctx, `SELECT d.organization_id, d.site_id, d.device_group_id, d.platform, coalesce(i.package_manager, '')
			FROM devices d LEFT JOIN device_inventory i ON i.device_id = d.id WHERE d.id = $1`, deviceID).Scan(&org, &site, &group, &platform, &pm)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		} else if err != nil {
			return err
		}
		if !c.Can(rbac.PermSoftwareView, rbac.Site(org, site)) {
			return apperr.NotFound()
		}
		rows, err := tx.Query(ctx, `SELECT `+policyColumns+policyFrom+`
			WHERE p.organization_id = $1 AND (p.scope = 'org' OR (p.scope = 'site' AND p.site_id = $2) OR (p.scope = 'group' AND p.group_id = $3))
			ORDER BY lower(c.name), p.id`, org, site, group)
		if err != nil {
			return err
		}
		var ps []*Policy
		for rows.Next() {
			p, err := scanPolicy(rows)
			if err != nil {
				rows.Close()
				return err
			}
			if src := p.source(); src.platform == platform && (src.inventory == "" || src.inventory == pm) {
				ps = append(ps, p)
			}
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		for _, p := range ps {
			if p.Source == SourceOffice && p.office != nil {
				dp, err := s.officeDevicePolicy(ctx, tx, p, deviceID)
				if err != nil {
					return err
				}
				out = append(out, dp)
				continue
			}
			have, err := installedOf(ctx, tx, []uuid.UUID{deviceID}, p.Identifier)
			if err != nil {
				return err
			}
			dp := DevicePolicy{PolicyID: p.ID, EntryName: p.EntryName, Identifier: p.Identifier, Source: p.Source, Scope: p.Scope,
				Action: p.Action, LastAppliedAt: p.LastAppliedAt, Status: StatusDisabled}
			if p.Enabled && p.EntryEnabled {
				dp.Status = p.evaluate(p.Action, have[deviceID]).Status
			}
			out = append(out, dp)
		}
		return nil
	})
	return out, err
}

// officeDevicePolicy is how an Office policy stands for one device.
func (s *Service) officeDevicePolicy(ctx context.Context, tx pgx.Tx, p *Policy, deviceID uuid.UUID) (DevicePolicy, error) {
	dp := DevicePolicy{PolicyID: p.ID, EntryName: p.EntryName, Identifier: p.Identifier, Source: p.Source, Scope: p.Scope,
		Action: p.Action, LastAppliedAt: p.LastAppliedAt, Status: StatusDisabled}
	if !p.Enabled || !p.EntryEnabled {
		return dp, nil
	}
	ids := []uuid.UUID{deviceID}
	present, total, err := officePresent(ctx, tx, ids, *p.office)
	if err != nil {
		return dp, err
	}
	dec := EvaluateOffice(p.Action, *p.office, present[deviceID], total)
	dp.Status = dec.Status
	if dec.Action != nil {
		blocked, err := officeBlocked(ctx, tx, ids, p.CatalogEntryID)
		if err != nil {
			return dp, err
		}
		if note := blocked[deviceID]; note != "" {
			dp.Status, dp.Note = StatusBlocked, note
		}
	}
	return dp, nil
}
