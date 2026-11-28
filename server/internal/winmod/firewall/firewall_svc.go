package firewall

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Limits of a template.
const (
	MaxTemplateRules = 200
	maxTemplateBytes = 64 << 10
	// maxSnapshotAge is how old a stored read may be when a drift check uses
	// it: the status is read hourly on its own.
	maxSnapshotAge = 2 * time.Hour
)

// Template rule "ensure" values.
const (
	EnsurePresent = "present"
	EnsureAbsent  = "absent"
)

// Drift statuses and finding kinds.
const (
	StatusCompliant = "compliant"
	StatusDrifted   = "drifted"
	// StatusUnchecked is what a device that was never checked reports.
	StatusUnchecked = "unchecked"

	KindMissing   = "missing"
	KindMismatch  = "mismatch"
	KindForbidden = "forbidden"
	KindProfile   = "profile"
)

// TemplateRule is one rule a template says must be present (and enabled, with
// the stated settings) or absent. A setting left empty is not compared.
type TemplateRule struct {
	Ensure        string `json:"ensure"`
	DisplayName   string `json:"displayName"`
	Direction     string `json:"direction,omitempty"`
	Action        string `json:"action,omitempty"`
	Profile       string `json:"profile,omitempty"`
	Protocol      string `json:"protocol,omitempty"`
	LocalPort     string `json:"localPort,omitempty"`
	RemotePort    string `json:"remotePort,omitempty"`
	Program       string `json:"program,omitempty"`
	RemoteAddress string `json:"remoteAddress,omitempty"`
}

// ProfileSetting is what a template says of a profile; a nil or empty setting
// is not compared.
type ProfileSetting struct {
	Enabled               *bool  `json:"enabled,omitempty"`
	DefaultInboundAction  string `json:"defaultInboundAction,omitempty"`
	DefaultOutboundAction string `json:"defaultOutboundAction,omitempty"`
}

// Content is what a template says: the profiles and the rules.
type Content struct {
	Profiles map[string]ProfileSetting `json:"profiles"`
	Rules    []TemplateRule            `json:"rules"`
}

// Template is an organization's firewall policy.
type Template struct {
	ID             uuid.UUID `json:"id"`
	OrganizationID uuid.UUID `json:"organizationId"`
	Name           string    `json:"name"`
	Description    string    `json:"description"`
	Preset         string    `json:"preset"`
	Content
	CreatedAt time.Time `json:"createdAt"`
	UpdatedAt time.Time `json:"updatedAt"`
}

// TemplateInput creates or replaces a template. With a Preset and neither
// profiles nor rules, the preset's content is copied.
type TemplateInput struct {
	OrganizationID uuid.UUID `json:"organizationId"`
	Name           string    `json:"name"`
	Description    string    `json:"description"`
	Preset         string    `json:"preset"`
	Content
}

// Preset is a template that ships with the server.
type Preset struct {
	Key         string `json:"key"`
	Name        string `json:"name"`
	Description string `json:"description"`
	Content
}

func on() *bool { t := true; return &t }

// Presets lists the templates that ship with the server.
func Presets() []Preset {
	deny := map[string]ProfileSetting{}
	for _, n := range ProfileNames {
		deny[n] = ProfileSetting{Enabled: on(), DefaultInboundAction: "Block", DefaultOutboundAction: "Allow"}
	}
	return []Preset{
		{
			Key: "default-deny", Name: "Default deny",
			Description: "Every profile on, inbound traffic blocked unless a rule allows it, outbound allowed.",
			Content:     Content{Profiles: deny, Rules: []TemplateRule{}},
		},
		{
			Key: "allow-known-services", Name: "Allow known services",
			Description: "Default deny, plus ping and Remote Desktop from the local subnet.",
			Content: Content{Profiles: deny, Rules: []TemplateRule{
				{Ensure: EnsurePresent, DisplayName: "Allow ping (ICMPv4) from local subnet", Direction: "Inbound", Action: "Allow", Protocol: "ICMPv4", RemoteAddress: "LocalSubnet"},
				{Ensure: EnsurePresent, DisplayName: "Allow Remote Desktop from local subnet", Direction: "Inbound", Action: "Allow", Protocol: "TCP", LocalPort: "3389", RemoteAddress: "LocalSubnet"},
			}},
		},
	}
}

func presetByKey(key string) (Preset, bool) {
	for _, p := range Presets() {
		if p.Key == key {
			return p, true
		}
	}
	return Preset{}, false
}

// Normalize checks a template's content and returns it in its stored form.
func (ct *Content) Normalize() error {
	f := apperr.Fields{}
	if ct.Profiles == nil {
		ct.Profiles = map[string]ProfileSetting{}
	}
	if ct.Rules == nil {
		ct.Rules = []TemplateRule{}
	}
	for name, ps := range ct.Profiles {
		field := "profiles." + name
		f.Check(slices.Contains(ProfileNames, name), field, "Use Domain, Private or Public.")
		f.Check(ps.DefaultInboundAction == "" || slices.Contains(RuleActions, ps.DefaultInboundAction), field, "Choose Allow or Block for the inbound default.")
		f.Check(ps.DefaultOutboundAction == "" || slices.Contains(RuleActions, ps.DefaultOutboundAction), field, "Choose Allow or Block for the outbound default.")
	}
	f.Check(len(ct.Rules) <= MaxTemplateRules, "rules", fmt.Sprintf("Keep a template to %d rules or fewer.", MaxTemplateRules))
	seen := map[string]bool{}
	for i := range ct.Rules {
		r := &ct.Rules[i]
		field := fmt.Sprintf("rules[%d]", i)
		if r.Ensure == "" {
			r.Ensure = EnsurePresent
		}
		r.DisplayName = strings.TrimSpace(r.DisplayName)
		f.Check(r.Ensure == EnsurePresent || r.Ensure == EnsureAbsent, field+".ensure", "Use present or absent.")
		f.Check(r.DisplayName != "" && len(r.DisplayName) <= 256 && NamePattern.MatchString(r.DisplayName), field+".displayName", "Enter a name of up to 256 characters without * ? [ ].")
		key := strings.ToLower(r.DisplayName)
		f.Check(!seen[key], field+".displayName", "Another rule has this name.")
		seen[key] = true
		if r.Ensure == EnsureAbsent {
			f.Check(*r == TemplateRule{Ensure: EnsureAbsent, DisplayName: r.DisplayName}, field, "A rule that must be absent has a name only.")
			continue
		}
		f.Check(slices.Contains(Directions, r.Direction), field+".direction", "Choose Inbound or Outbound.")
		f.Check(slices.Contains(RuleActions, r.Action), field+".action", "Choose Allow or Block.")
		f.Check(r.Profile == "" || ProfilesPattern.MatchString(r.Profile), field+".profile", "Use Any or a list of Domain, Private and Public.")
		f.Check(r.Protocol == "" || ProtocolPattern.MatchString(r.Protocol), field+".protocol", "Use Any, TCP, UDP, ICMPv4, ICMPv6 or a number.")
		f.Check(r.LocalPort == "" || PortsPattern.MatchString(r.LocalPort), field+".localPort", "Use Any, ports or ranges such as 80,443,8000-8100.")
		f.Check(r.RemotePort == "" || PortsPattern.MatchString(r.RemotePort), field+".remotePort", "Use Any, ports or ranges such as 80,443,8000-8100.")
		f.Check(r.Program == "" || (len(r.Program) <= 512 && ProgramPattern.MatchString(r.Program)), field+".program", "Use Any, System or a full path.")
		f.Check(r.RemoteAddress == "" || (len(r.RemoteAddress) <= 512 && AddressPattern.MatchString(r.RemoteAddress)), field+".remoteAddress", "Use addresses, subnets, ranges or keywords such as LocalSubnet.")
		if (r.LocalPort != "" && r.LocalPort != "Any") || (r.RemotePort != "" && r.RemotePort != "Any") {
			f.Check(r.Protocol == "TCP" || r.Protocol == "UDP", field+".protocol", "Ports need the TCP or UDP protocol.")
		}
	}
	if err := f.Err(); err != nil {
		return err
	}
	if b, _ := json.Marshal(ct); len(b) > maxTemplateBytes {
		return apperr.Invalid("rules", "The template is too large.")
	}
	return nil
}

func (in *TemplateInput) check() error {
	in.Name, in.Description = strings.TrimSpace(in.Name), strings.TrimSpace(in.Description)
	f := apperr.Fields{}
	f.Check(in.OrganizationID != uuid.Nil, "organizationId", "Choose an organization.")
	f.Check(in.Name != "" && len(in.Name) <= 100, "name", "Enter a name of up to 100 characters.")
	f.Check(len(in.Description) <= 1000, "description", "Keep the description under 1000 characters.")
	if in.Preset != "" {
		p, ok := presetByKey(in.Preset)
		f.Check(ok, "preset", "That preset does not exist.")
		if ok && len(in.Profiles) == 0 && len(in.Rules) == 0 {
			in.Content = p.Content
		}
	}
	if err := f.Err(); err != nil {
		return err
	}
	return in.Content.Normalize()
}

// Finding is one way a device differs from a template.
type Finding struct {
	Kind    string `json:"kind"`
	Subject string `json:"subject"`
	Detail  string `json:"detail"`
}

// Drift is the result of comparing a device with a template.
type Drift struct {
	DeviceID     uuid.UUID  `json:"deviceId"`
	TemplateID   *uuid.UUID `json:"templateId"`
	TemplateName string     `json:"templateName"`
	Status       string     `json:"status"`
	// Incomplete says the rules read was cut off, so a rule it does not show
	// may still exist on the device.
	Incomplete bool       `json:"incomplete"`
	Findings   []Finding  `json:"findings"`
	CheckedAt  *time.Time `json:"checkedAt"`
}

// Service holds the firewall templates and drift checks.
type Service struct {
	db    *database.DB
	audit *audit.Logger
	now   func() time.Time
}

// NewService builds the service.
func NewService(db *database.DB, auditLog *audit.Logger) *Service {
	return &Service{db: db, audit: auditLog, now: time.Now}
}

func requireManage(c access.Caller, org uuid.UUID) error {
	if c.Principal == nil {
		return apperr.Forbidden()
	}
	return c.Require(rbac.PermDeviceConfigure, rbac.Org(org))
}

const templateColumns = `id, organization_id, name, description, preset, profiles, rules, created_at, updated_at`

func scanTemplate(row pgx.Row) (*Template, error) {
	var t Template
	var profiles, rules []byte
	if err := row.Scan(&t.ID, &t.OrganizationID, &t.Name, &t.Description, &t.Preset, &profiles, &rules, &t.CreatedAt, &t.UpdatedAt); err != nil {
		return nil, err
	}
	if err := json.Unmarshal(profiles, &t.Profiles); err != nil {
		return nil, fmt.Errorf("firewall: a template's profiles: %w", err)
	}
	if err := json.Unmarshal(rules, &t.Rules); err != nil {
		return nil, fmt.Errorf("firewall: a template's rules: %w", err)
	}
	return &t, nil
}

func (s *Service) auditTemplate(ctx context.Context, tx pgx.Tx, c access.Caller, action string, t *Template) error {
	return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: action, OrganizationID: t.OrganizationID,
		TargetType: "firewall_template", TargetID: t.ID.String(), Outcome: audit.Success,
		Details: map[string]any{"name": t.Name, "preset": t.Preset, "rules": len(t.Rules)}})
}

func uniqueName(err error) error {
	if database.IsUniqueViolation(err) {
		return apperr.Invalid("name", "This organization already has a template with this name.")
	}
	return err
}

// CreateTemplate saves a template for an organization.
func (s *Service) CreateTemplate(ctx context.Context, c access.Caller, in TemplateInput) (*Template, error) {
	if c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	if err := in.check(); err != nil {
		return nil, err
	}
	if err := requireManage(c, in.OrganizationID); err != nil {
		return nil, err
	}
	profiles, _ := json.Marshal(in.Profiles)
	rules, _ := json.Marshal(in.Rules)
	var out *Template
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		t, err := scanTemplate(tx.QueryRow(ctx, `INSERT INTO firewall_templates (organization_id, name, description, preset, profiles, rules, created_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7) RETURNING `+templateColumns,
			in.OrganizationID, in.Name, in.Description, in.Preset, profiles, rules, c.Actor.ID))
		if err != nil {
			return uniqueName(err)
		}
		out = t
		return s.auditTemplate(ctx, tx, c, "firewall.template.create", t)
	})
	return out, err
}

func (s *Service) loadTemplate(ctx context.Context, tx pgx.Tx, id uuid.UUID, lock bool) (*Template, error) {
	q := `SELECT ` + templateColumns + ` FROM firewall_templates WHERE id = $1`
	if lock {
		q += ` FOR UPDATE`
	}
	t, err := scanTemplate(tx.QueryRow(ctx, q, id))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return t, err
}

// ListTemplates returns the templates the caller may view, for one
// organization or (with uuid.Nil) every one.
func (s *Service) ListTemplates(ctx context.Context, c access.Caller, org uuid.UUID) ([]*Template, error) {
	out := []*Template{}
	if !c.CanAnywhere(rbac.PermDeviceView) {
		return out, nil
	}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+templateColumns+` FROM firewall_templates
			WHERE ($1 = '00000000-0000-0000-0000-000000000000'::uuid OR organization_id = $1)
			ORDER BY lower(name), id LIMIT 500`, org)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			t, err := scanTemplate(rows)
			if err != nil {
				return err
			}
			if c.CanInOrg(rbac.PermDeviceView, t.OrganizationID) {
				out = append(out, t)
			}
		}
		return rows.Err()
	})
	return out, err
}

// UpdateTemplate replaces a template's name, description and content.
func (s *Service) UpdateTemplate(ctx context.Context, c access.Caller, id uuid.UUID, in TemplateInput) (*Template, error) {
	if c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	var out *Template
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		cur, err := s.loadTemplate(ctx, tx, id, true)
		if err != nil {
			return err
		}
		if !c.CanInOrg(rbac.PermDeviceView, cur.OrganizationID) {
			return apperr.NotFound()
		}
		if err := requireManage(c, cur.OrganizationID); err != nil {
			return err
		}
		in.OrganizationID = cur.OrganizationID
		if err := in.check(); err != nil {
			return err
		}
		profiles, _ := json.Marshal(in.Profiles)
		rules, _ := json.Marshal(in.Rules)
		if _, err := tx.Exec(ctx, `UPDATE firewall_templates SET name = $2, description = $3, preset = $4, profiles = $5, rules = $6 WHERE id = $1`,
			id, in.Name, in.Description, in.Preset, profiles, rules); err != nil {
			return uniqueName(err)
		}
		if out, err = s.loadTemplate(ctx, tx, id, false); err != nil {
			return err
		}
		return s.auditTemplate(ctx, tx, c, "firewall.template.update", out)
	})
	return out, err
}

// DeleteTemplate removes a template and the drift results that used it.
func (s *Service) DeleteTemplate(ctx context.Context, c access.Caller, id uuid.UUID) error {
	if c.Principal == nil {
		return apperr.Forbidden()
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		cur, err := s.loadTemplate(ctx, tx, id, true)
		if err != nil {
			return err
		}
		if !c.CanInOrg(rbac.PermDeviceView, cur.OrganizationID) {
			return apperr.NotFound()
		}
		if err := requireManage(c, cur.OrganizationID); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM firewall_templates WHERE id = $1`, id); err != nil {
			return err
		}
		return s.auditTemplate(ctx, tx, c, "firewall.template.delete", cur)
	})
}

// Compare lists how a device's firewall differs from a template. status is
// the device's profiles; rules its enabled rules.
func Compare(t Content, status Status, rules Rules) []Finding {
	out := []Finding{}
	names := make([]string, 0, len(t.Profiles))
	for n := range t.Profiles {
		names = append(names, n)
	}
	sort.Strings(names)
	for _, n := range names {
		want := t.Profiles[n]
		i := slices.IndexFunc(status.Profiles, func(p Profile) bool { return strings.EqualFold(p.Name, n) })
		if i < 0 {
			continue
		}
		have := status.Profiles[i]
		var diffs []string
		if want.Enabled != nil && *want.Enabled != have.Enabled {
			diffs = append(diffs, fmt.Sprintf("enabled: expected %t, found %t", *want.Enabled, have.Enabled))
		}
		if want.DefaultInboundAction != "" && !strings.EqualFold(want.DefaultInboundAction, have.DefaultInboundAction) {
			diffs = append(diffs, fmt.Sprintf("inbound default: expected %s, found %s", want.DefaultInboundAction, have.DefaultInboundAction))
		}
		if want.DefaultOutboundAction != "" && !strings.EqualFold(want.DefaultOutboundAction, have.DefaultOutboundAction) {
			diffs = append(diffs, fmt.Sprintf("outbound default: expected %s, found %s", want.DefaultOutboundAction, have.DefaultOutboundAction))
		}
		if len(diffs) > 0 {
			out = append(out, Finding{Kind: KindProfile, Subject: have.Name, Detail: strings.Join(diffs, "; ")})
		}
	}
	for _, want := range t.Rules {
		var named []Rule
		for _, r := range rules.Rules {
			if strings.EqualFold(r.DisplayName, want.DisplayName) {
				named = append(named, r)
			}
		}
		if want.Ensure == EnsureAbsent {
			if len(named) > 0 {
				out = append(out, Finding{Kind: KindForbidden, Subject: want.DisplayName, Detail: "An enabled rule with this name exists but the template says it must not."})
			}
			continue
		}
		if len(named) == 0 {
			out = append(out, Finding{Kind: KindMissing, Subject: want.DisplayName, Detail: "No enabled rule with this name exists."})
			continue
		}
		var diffs []string
		for _, r := range named {
			d := ruleDiffs(want, r)
			if len(d) == 0 {
				diffs = nil
				break
			}
			if diffs == nil {
				diffs = d
			}
		}
		if len(diffs) > 0 {
			out = append(out, Finding{Kind: KindMismatch, Subject: want.DisplayName, Detail: strings.Join(diffs, "; ")})
		}
	}
	return out
}

func ruleDiffs(want TemplateRule, have Rule) []string {
	var d []string
	eq := func(field, w, h string) {
		if w != "" && !strings.EqualFold(w, h) {
			d = append(d, fmt.Sprintf("%s: expected %s, found %s", field, w, h))
		}
	}
	set := func(field, w, h string, expand func(string) []string) {
		if w != "" && !slices.Equal(expand(w), expand(h)) {
			d = append(d, fmt.Sprintf("%s: expected %s, found %s", field, w, h))
		}
	}
	eq("direction", want.Direction, have.Direction)
	eq("action", want.Action, have.Action)
	eq("protocol", want.Protocol, have.Protocol)
	eq("program", want.Program, have.Program)
	set("profile", want.Profile, have.Profile, expandProfiles)
	set("localPort", want.LocalPort, have.LocalPort, listSet)
	set("remotePort", want.RemotePort, have.RemotePort, listSet)
	set("remoteAddress", want.RemoteAddress, have.RemoteAddress, listSet)
	return d
}

// listSet is a comma-separated list as a sorted, lower-case set, so that the
// order a computer reports it in does not matter.
func listSet(s string) []string {
	var out []string
	for _, p := range strings.Split(s, ",") {
		if p = strings.ToLower(strings.TrimSpace(p)); p != "" {
			out = append(out, p)
		}
	}
	sort.Strings(out)
	return slices.Compact(out)
}

// expandProfiles reads Any as all three profiles.
func expandProfiles(s string) []string {
	l := listSet(s)
	if slices.Contains(l, "any") || len(l) == 0 {
		return []string{"domain", "private", "public"}
	}
	return l
}

// snapshot reads a stored result of a read action for a device.
func (s *Service) snapshot(ctx context.Context, deviceID uuid.UUID, action, key string, v any) error {
	var taken time.Time
	var data []byte
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT taken_at, data FROM windows_module_snapshots
			WHERE device_id = $1 AND action = $2 AND params_hash = $3`, deviceID, action, key).Scan(&taken, &data)
	})
	if errors.Is(err, pgx.ErrNoRows) || (err == nil && s.now().Sub(taken) > maxSnapshotAge) {
		return apperr.Conflict("firewall_not_read", "Read the computer's firewall first: its stored profiles or rules are missing or old.")
	}
	if err != nil {
		return err
	}
	return json.Unmarshal(data, v)
}

// CheckDrift compares a device with a template from the device's stored
// firewall reads, stores the result as the device's last check and returns it.
func (s *Service) CheckDrift(ctx context.Context, c access.Caller, deviceID, templateID uuid.UUID) (*Drift, error) {
	if c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	d, err := devices.Lookup(ctx, s.db, c, deviceID)
	if err != nil {
		return nil, err
	}
	res := rbac.Site(d.OrganizationID, d.SiteID)
	if !c.Can(rbac.PermDeviceView, res) || d.Platform != "windows" {
		return nil, apperr.NotFound()
	}
	if err := c.Require(rbac.PermDeviceConfigure, res); err != nil {
		return nil, err
	}
	key, err := winmod.ParamsKey(DriftRulesParams())
	if err != nil {
		return nil, err
	}
	var st Status
	var rl Rules
	if err := s.snapshot(ctx, d.ID, "windows_firewall.status", "", &st); err != nil {
		return nil, err
	}
	if err := s.snapshot(ctx, d.ID, "windows_firewall.rules", key, &rl); err != nil {
		return nil, err
	}
	var out *Drift
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		t, err := s.loadTemplate(ctx, tx, templateID, false)
		if err != nil {
			return err
		}
		if t.OrganizationID != d.OrganizationID {
			return apperr.NotFound()
		}
		findings := Compare(t.Content, st, rl)
		out = &Drift{DeviceID: d.ID, TemplateID: &t.ID, TemplateName: t.Name, Status: StatusCompliant, Incomplete: rl.Truncated, Findings: findings}
		if len(findings) > 0 {
			out.Status = StatusDrifted
		}
		raw, _ := json.Marshal(findings)
		var at time.Time
		if err := tx.QueryRow(ctx, `INSERT INTO firewall_drift (device_id, organization_id, site_id, template_id, status, incomplete, findings, checked_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
			ON CONFLICT (device_id) DO UPDATE SET organization_id = EXCLUDED.organization_id, site_id = EXCLUDED.site_id,
				template_id = EXCLUDED.template_id, status = EXCLUDED.status, incomplete = EXCLUDED.incomplete,
				findings = EXCLUDED.findings, checked_by = EXCLUDED.checked_by, checked_at = now()
			RETURNING checked_at`,
			d.ID, d.OrganizationID, d.SiteID, t.ID, out.Status, out.Incomplete, raw, c.Actor.ID).Scan(&at); err != nil {
			return err
		}
		out.CheckedAt = &at
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "firewall.drift.check", OrganizationID: d.OrganizationID,
			SiteID: d.SiteID, DeviceID: d.ID, TargetType: "device", TargetID: d.ID.String(), Outcome: audit.Success,
			Details: map[string]any{"template": t.Name, "status": out.Status, "findings": len(findings)}})
	})
	return out, err
}

// GetDrift returns a device's last drift check, or one with the status
// "unchecked" when it was never checked.
func (s *Service) GetDrift(ctx context.Context, c access.Caller, deviceID uuid.UUID) (*Drift, error) {
	d, err := devices.Lookup(ctx, s.db, c, deviceID)
	if err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermDeviceView, rbac.Site(d.OrganizationID, d.SiteID)) || d.Platform != "windows" {
		return nil, apperr.NotFound()
	}
	out := &Drift{DeviceID: d.ID, Status: StatusUnchecked, Findings: []Finding{}}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var raw []byte
		var tid uuid.UUID
		var at time.Time
		err := tx.QueryRow(ctx, `SELECT f.template_id, t.name, f.status, f.incomplete, f.findings, f.checked_at
			FROM firewall_drift f JOIN firewall_templates t ON t.id = f.template_id WHERE f.device_id = $1`, d.ID).
			Scan(&tid, &out.TemplateName, &out.Status, &out.Incomplete, &raw, &at)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		out.TemplateID, out.CheckedAt = &tid, &at
		return json.Unmarshal(raw, &out.Findings)
	})
	return out, err
}
