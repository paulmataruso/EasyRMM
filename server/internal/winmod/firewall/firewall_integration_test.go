//go:build integration

package firewall

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

type env struct {
	t          *testing.T
	ctx        context.Context
	db         *database.DB
	svc        *Service
	acme       uuid.UUID
	globex     uuid.UUID
	hq         uuid.UUID
	branch     uuid.UUID
	win        uuid.UUID
	linux      uuid.UUID
	admin      access.Caller
	viewer     access.Caller
	siteTech   access.Caller
	otherAdmin access.Caller
}

func (e *env) exec(sql string, args ...any) (id uuid.UUID) {
	e.t.Helper()
	if err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(e.ctx, sql, args...).Scan(&id) }); err != nil {
		e.t.Fatal(err)
	}
	return id
}

func (e *env) caller(email string, role rbac.Role, org uuid.UUID, site *uuid.UUID) access.Caller {
	e.t.Helper()
	uid := e.exec(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	a := rbac.Assignment{Role: role, OrganizationID: org}
	if site != nil {
		a.SiteID = *site
	}
	p, err := rbac.NewPrincipal(uid, []rbac.Assignment{a})
	if err != nil {
		e.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: uid, Label: email})
}

func (e *env) device(org, site uuid.UUID, name, platform string) uuid.UUID {
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return e.exec(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, $3, $3, $4, $5, now(), now()) RETURNING id`, org, site, name, platform, key)
}

func (e *env) snapshot(device uuid.UUID, action, params string, taken time.Time, data any) {
	e.t.Helper()
	key := ""
	if params != "" {
		var err error
		if key, err = winmod.ParamsKey([]byte(params)); err != nil {
			e.t.Fatal(err)
		}
	}
	raw, _ := json.Marshal(data)
	err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(e.ctx, `INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, data)
			VALUES ($1, 'windows_firewall', $2, $3, $4, $5)
			ON CONFLICT (device_id, action, params_hash) DO UPDATE SET taken_at = EXCLUDED.taken_at, data = EXCLUDED.data`,
			device, action, key, taken, raw)
		return err
	})
	if err != nil {
		e.t.Fatal(err)
	}
}

func setup(t *testing.T) *env {
	inst := testdb.New(t)
	e := &env{t: t, ctx: context.Background(), db: inst.DB}
	e.svc = NewService(e.db, audit.New(e.db, nil))
	e.acme = e.exec(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	e.globex = e.exec(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	e.hq = e.exec(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, e.acme)
	e.branch = e.exec(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, e.acme)
	e.win = e.device(e.acme, e.hq, "win-hq", "windows")
	e.linux = e.device(e.acme, e.hq, "lin-hq", "linux")
	e.admin = e.caller("admin@acme.test", rbac.RoleOrgAdmin, e.acme, nil)
	e.viewer = e.caller("viewer@acme.test", rbac.RoleReadOnly, e.acme, nil)
	e.siteTech = e.caller("tech@acme.test", rbac.RoleSiteAdmin, e.acme, &e.branch)
	e.otherAdmin = e.caller("admin@globex.test", rbac.RoleOrgAdmin, e.globex, nil)
	return e
}

func TestTemplates(t *testing.T) {
	e := setup(t)
	in := TemplateInput{OrganizationID: e.acme, Name: "Baseline", Description: "d", Preset: "allow-known-services"}

	if _, err := e.svc.CreateTemplate(e.ctx, e.viewer, in); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("a viewer created a template: %v", err)
	}
	if _, err := e.svc.CreateTemplate(e.ctx, e.otherAdmin, in); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("another organization's administrator created a template: %v", err)
	}
	if _, err := e.svc.CreateTemplate(e.ctx, e.siteTech, in); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("a site-scoped user created an organization template: %v", err)
	}
	tpl, err := e.svc.CreateTemplate(e.ctx, e.admin, in)
	if err != nil {
		t.Fatal(err)
	}
	if tpl.Preset != "allow-known-services" || len(tpl.Rules) != 2 || len(tpl.Profiles) != 3 {
		t.Errorf("preset not copied: %+v", tpl)
	}
	if _, err := e.svc.CreateTemplate(e.ctx, e.admin, in); err == nil {
		t.Error("a duplicate name was accepted")
	} else if _, ok := apperr.As(err); !ok {
		t.Errorf("duplicate name error %v is not a validation error", err)
	}
	if _, err := e.svc.CreateTemplate(e.ctx, e.admin, TemplateInput{OrganizationID: e.acme, Name: "Bad", Rules: []TemplateRule{{DisplayName: "x*", Direction: "Inbound", Action: "Allow"}}}); err == nil {
		t.Error("an invalid template was accepted")
	}

	// Reading: the organization's viewer sees it, another organization does not.
	if l, err := e.svc.ListTemplates(e.ctx, e.viewer, uuid.Nil); err != nil || len(l) != 1 {
		t.Errorf("viewer lists %d: %v", len(l), err)
	}
	if l, _ := e.svc.ListTemplates(e.ctx, e.otherAdmin, uuid.Nil); len(l) != 0 {
		t.Errorf("another organization lists %d templates", len(l))
	}
	if l, _ := e.svc.ListTemplates(e.ctx, e.otherAdmin, e.acme); len(l) != 0 {
		t.Errorf("another organization lists %d templates by id", len(l))
	}

	// Changing and deleting.
	up := TemplateInput{Name: "Baseline v2", Content: Content{Rules: []TemplateRule{{Ensure: EnsureAbsent, DisplayName: "Telnet"}}}}
	if _, err := e.svc.UpdateTemplate(e.ctx, e.viewer, tpl.ID, up); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("viewer update: %v", err)
	}
	if _, err := e.svc.UpdateTemplate(e.ctx, e.otherAdmin, tpl.ID, up); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's update: %v", err)
	}
	got, err := e.svc.UpdateTemplate(e.ctx, e.admin, tpl.ID, up)
	if err != nil || got.Name != "Baseline v2" || len(got.Rules) != 1 || got.OrganizationID != e.acme {
		t.Fatalf("update: %v %+v", err, got)
	}
	if err := e.svc.DeleteTemplate(e.ctx, e.viewer, tpl.ID); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("viewer delete: %v", err)
	}
	if err := e.svc.DeleteTemplate(e.ctx, e.otherAdmin, tpl.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's delete: %v", err)
	}
	if err := e.svc.DeleteTemplate(e.ctx, e.admin, tpl.ID); err != nil {
		t.Fatal(err)
	}
	if err := e.svc.DeleteTemplate(e.ctx, e.admin, tpl.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("second delete: %v", err)
	}

	// Every change is in the audit log.
	var n int
	err = e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT count(*) FROM audit_log WHERE action LIKE 'firewall.template.%'`).Scan(&n)
	})
	if err != nil || n != 3 {
		t.Errorf("%d audit rows (%v), want 3", n, err)
	}
}

func TestDrift(t *testing.T) {
	e := setup(t)
	tpl, err := e.svc.CreateTemplate(e.ctx, e.admin, TemplateInput{OrganizationID: e.acme, Name: "Baseline", Content: Content{
		Profiles: map[string]ProfileSetting{"Public": {Enabled: bl(true), DefaultInboundAction: "Block"}},
		Rules: []TemplateRule{
			{DisplayName: "Allow RDP", Direction: "Inbound", Action: "Allow", Protocol: "TCP", LocalPort: "3389"},
			{Ensure: EnsureAbsent, DisplayName: "Legacy FTP"},
		}}})
	if err != nil {
		t.Fatal(err)
	}
	other, err := e.svc.CreateTemplate(e.ctx, e.otherAdmin, TemplateInput{OrganizationID: e.globex, Name: "Theirs", Preset: "default-deny"})
	if err != nil {
		t.Fatal(err)
	}

	// Never checked.
	d, err := e.svc.GetDrift(e.ctx, e.viewer, e.win)
	if err != nil || d.Status != StatusUnchecked || d.CheckedAt != nil || len(d.Findings) != 0 {
		t.Fatalf("before any check: %v %+v", err, d)
	}
	// Without stored reads there is nothing to compare.
	if _, err := e.svc.CheckDrift(e.ctx, e.admin, e.win, tpl.ID); err == nil {
		t.Fatal("a check ran without a stored read")
	} else if ae, ok := apperr.As(err); !ok || ae.Code != "firewall_not_read" {
		t.Fatalf("check without a read: %v", err)
	}

	status := Status{Profiles: []Profile{{Name: "Public", Enabled: false, DefaultInboundAction: "Allow", DefaultOutboundAction: "Allow"}}}
	rules := Rules{Total: 1, Returned: 1, Rules: []Rule{{DisplayName: "Legacy FTP", Direction: "Inbound", Action: "Allow", Enabled: true, Profile: "Any", Protocol: "TCP", LocalPort: "21", RemotePort: "Any", Program: "Any", RemoteAddress: "Any"}}}
	now := time.Now()
	e.snapshot(e.win, "windows_firewall.status", "", now, status)
	// A stale rules snapshot is refused too.
	e.snapshot(e.win, "windows_firewall.rules", string(DriftRulesParams()), now.Add(-3*time.Hour), rules)
	if _, err := e.svc.CheckDrift(e.ctx, e.admin, e.win, tpl.ID); err == nil {
		t.Fatal("a check ran on a stale read")
	}
	e.snapshot(e.win, "windows_firewall.rules", string(DriftRulesParams()), now, rules)

	// Permissions: a viewer may read drift, not run a check; the other
	// organization cannot see the device; a template of another organization
	// is not found; a Linux computer is not offered.
	if _, err := e.svc.CheckDrift(e.ctx, e.viewer, e.win, tpl.ID); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("viewer check: %v", err)
	}
	if _, err := e.svc.CheckDrift(e.ctx, e.otherAdmin, e.win, tpl.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's check: %v", err)
	}
	if _, err := e.svc.CheckDrift(e.ctx, e.siteTech, e.win, tpl.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a technician of another site checked this site's computer: %v", err)
	}
	if _, err := e.svc.CheckDrift(e.ctx, e.admin, e.win, other.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a template of another organization: %v", err)
	}
	if _, err := e.svc.CheckDrift(e.ctx, e.admin, e.linux, tpl.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a Linux computer: %v", err)
	}

	d, err = e.svc.CheckDrift(e.ctx, e.admin, e.win, tpl.ID)
	if err != nil {
		t.Fatal(err)
	}
	if d.Status != StatusDrifted || d.Incomplete || d.TemplateName != "Baseline" || d.CheckedAt == nil || kinds(d.Findings) != "profile:Public,missing:Allow RDP,forbidden:Legacy FTP" {
		t.Fatalf("first check: %+v", d)
	}

	// The result is stored, and visible to a viewer, not to another organization.
	got, err := e.svc.GetDrift(e.ctx, e.viewer, e.win)
	if err != nil || got.Status != StatusDrifted || len(got.Findings) != 3 || got.TemplateID == nil || *got.TemplateID != tpl.ID {
		t.Fatalf("stored result: %v %+v", err, got)
	}
	if _, err := e.svc.GetDrift(e.ctx, e.otherAdmin, e.win); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization read the drift: %v", err)
	}
	if _, err := e.svc.GetDrift(e.ctx, e.viewer, e.linux); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("drift of a Linux computer: %v", err)
	}

	// Fixing the computer and checking again replaces the row; a cut-off read is flagged.
	status.Profiles[0] = Profile{Name: "Public", Enabled: true, DefaultInboundAction: "Block", DefaultOutboundAction: "Allow"}
	rules = Rules{Total: 5, Returned: 1, Truncated: true, Rules: []Rule{{DisplayName: "Allow RDP", Direction: "Inbound", Action: "Allow", Enabled: true, Profile: "Any", Protocol: "TCP", LocalPort: "3389", RemotePort: "Any", Program: "Any", RemoteAddress: "Any"}}}
	e.snapshot(e.win, "windows_firewall.status", "", time.Now(), status)
	e.snapshot(e.win, "windows_firewall.rules", string(DriftRulesParams()), time.Now(), rules)
	d, err = e.svc.CheckDrift(e.ctx, e.admin, e.win, tpl.ID)
	if err != nil || d.Status != StatusCompliant || !d.Incomplete || len(d.Findings) != 0 {
		t.Fatalf("second check: %v %+v", err, d)
	}
	var rows int
	err = e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT count(*) FROM firewall_drift WHERE device_id = $1`, e.win).Scan(&rows)
	})
	if err != nil || rows != 1 {
		t.Errorf("%d drift rows (%v), want 1", rows, err)
	}

	// Deleting the template removes the results that used it.
	if err := e.svc.DeleteTemplate(e.ctx, e.admin, tpl.ID); err != nil {
		t.Fatal(err)
	}
	if d, err = e.svc.GetDrift(e.ctx, e.admin, e.win); err != nil || d.Status != StatusUnchecked {
		t.Errorf("after the template was deleted: %v %+v", err, d)
	}
}

// TestRowLevelSecurity asks the database directly, with a scope that holds
// only another organization: the policies, not the service, must hide rows.
func TestRowLevelSecurity(t *testing.T) {
	e := setup(t)
	tpl, err := e.svc.CreateTemplate(e.ctx, e.admin, TemplateInput{OrganizationID: e.acme, Name: "Baseline", Preset: "default-deny"})
	if err != nil {
		t.Fatal(err)
	}
	e.snapshot(e.win, "windows_firewall.status", "", time.Now(), Status{Profiles: []Profile{}})
	e.snapshot(e.win, "windows_firewall.rules", string(DriftRulesParams()), time.Now(), Rules{Rules: []Rule{}})
	if _, err := e.svc.CheckDrift(e.ctx, e.admin, e.win, tpl.ID); err != nil {
		t.Fatal(err)
	}
	count := func(c access.Caller, table string) (n int) {
		t.Helper()
		err := e.db.ReadTx(e.ctx, c.Scope, func(tx pgx.Tx) error {
			return tx.QueryRow(e.ctx, `SELECT count(*) FROM `+table).Scan(&n)
		})
		if err != nil {
			t.Fatal(err)
		}
		return n
	}
	for _, table := range []string{"firewall_templates", "firewall_drift"} {
		if n := count(e.admin, table); n != 1 {
			t.Errorf("%s: the organization's administrator sees %d rows", table, n)
		}
		if n := count(e.otherAdmin, table); n != 0 {
			t.Errorf("%s: another organization sees %d rows", table, n)
		}
	}
	// A write for another organization is refused by the policy.
	err = e.db.InTx(e.ctx, e.otherAdmin.Scope, func(tx pgx.Tx) error {
		_, err := tx.Exec(e.ctx, `INSERT INTO firewall_templates (organization_id, name) VALUES ($1, 'sneaky')`, e.acme)
		return err
	})
	if err == nil {
		t.Error("another organization wrote a template")
	}
	// The module names the snapshot table accepts include this module and WinRM.
	for _, m := range []string{"windows_firewall", "winrm"} {
		err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error {
			_, err := tx.Exec(e.ctx, `INSERT INTO windows_module_snapshots (device_id, module, action, taken_at, data) VALUES ($1, $2, $2 || '.probe', now(), '{}')`, e.win, m)
			return err
		})
		if err != nil {
			t.Errorf("snapshot for module %s: %v", m, err)
		}
	}
}
