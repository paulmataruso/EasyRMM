//go:build integration

package software

import (
	"context"
	"crypto/rand"
	"errors"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// Office deployments and install on check-in: the object and its rules (unattended, scope, isolation), Install now,
// the engine's inheritance, its back-off, the opt-out, and that nothing is repeated.
func TestOfficeDeploymentsAndAutoInstall(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	db := inst.DB
	exec := func(sql string, args ...any) (id uuid.UUID) {
		t.Helper()
		if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(ctx, sql, args...).Scan(&id) }); err != nil {
			t.Fatal(err)
		}
		return id
	}
	run := func(sql string, args ...any) {
		t.Helper()
		if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(ctx, sql, args...); return err }); err != nil {
			t.Fatal(err)
		}
	}
	acme := exec(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	globex := exec(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	hq := exec(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, acme)
	branch := exec(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, acme)
	gOther := exec(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Elsewhere') RETURNING id`, globex)
	front := exec(`INSERT INTO device_groups (organization_id, site_id, name) VALUES ($1, $2, 'Front desk') RETURNING id`, acme, hq)
	win := func(site uuid.UUID, group *uuid.UUID, name string) uuid.UUID {
		key := make([]byte, 32)
		_, _ = rand.Read(key)
		id := exec(`INSERT INTO devices (organization_id, site_id, device_group_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
			VALUES ($1, $2, $3, $4, $4, 'windows', $5, now(), now()) RETURNING id`, acme, site, group, name, key)
		exec(`INSERT INTO device_inventory (device_id, hash, data, package_manager) VALUES ($1, repeat('a', 64), '{}', '') RETURNING device_id`, id)
		return id
	}
	desk, hqPC, brPC := win(hq, &front, "desk"), win(hq, nil, "hq-pc"), win(branch, nil, "branch-pc")
	exec(`INSERT INTO device_software (device_id, name, version) VALUES ($1, 'Microsoft Office LTSC Professional Plus 2024 - en-us', '16.0') RETURNING device_id`, brPC)

	userID := exec(`INSERT INTO users (email, display_name) VALUES ('admin@acme.test', 'Admin') RETURNING id`)
	p, _ := rbac.NewPrincipal(userID, []rbac.Assignment{{Role: rbac.RoleOrgAdmin, OrganizationID: acme}})
	c := access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: userID, Label: "admin"})
	viewerID := exec(`INSERT INTO users (email, display_name) VALUES ('viewer@acme.test', 'Viewer') RETURNING id`)
	vp, _ := rbac.NewPrincipal(viewerID, []rbac.Assignment{{Role: rbac.RoleReadOnly, OrganizationID: acme}})
	vc := access.User(vp, auth.DataScope(vp), audit.Actor{Type: audit.ActorUser, ID: viewerID, Label: "viewer"})
	fj := &fakeJobs{}
	s := New(db, audit.New(db, nil), fj)

	cfg := func(mut func(*office.Request)) office.Request {
		r := office.Request{Products: []string{"ProPlus2024Volume"}, Languages: []string{"en-us"}, Edition: "64",
			Activation: office.Activation{Mode: office.ModeKMS, KMSHost: "kms.acme.test"}, AcceptEULA: true}
		if mut != nil {
			mut(&r)
		}
		return r
	}
	auto := true
	dep := func(name, scope string, site, group *uuid.UUID, a bool, r office.Request) DeploymentInput {
		return DeploymentInput{Name: name, Scope: scope, SiteID: site, GroupID: group, Config: r, AutoInstall: &a}
	}

	// The object: an unattended, accepted choice only; a viewer and another organization are refused.
	for _, bad := range []office.Request{
		cfg(func(r *office.Request) { r.AcceptEULA = false }),
		cfg(func(r *office.Request) { r.Source = "elsewhere" }),
		cfg(func(r *office.Request) { r.Products = nil }),
	} {
		if _, err := s.CreateDeployment(ctx, c, acme, dep("Bad", ScopeOrg, nil, nil, false, bad)); !errors.Is(err, apperr.ErrInvalid) {
			t.Fatalf("bad deployment saved: %v", err)
		}
	}
	if _, err := s.CreateDeployment(ctx, vc, acme, dep("Nope", ScopeOrg, nil, nil, false, cfg(nil))); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("viewer: %v", err)
	}
	if _, err := s.CreateDeployment(ctx, c, globex, dep("Foreign", ScopeOrg, nil, nil, false, cfg(nil))); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("other organization: %v", err)
	}
	if _, err := s.CreateDeployment(ctx, c, acme, dep("Wrong site", ScopeSite, &gOther, nil, false, cfg(nil))); err == nil {
		t.Fatal("a site of another organization accepted")
	}
	// A one-off option never reaches the stored choice.
	d, err := s.CreateDeployment(ctx, c, acme, dep("Office LTSC 2024", ScopeOrg, nil, nil, false, cfg(func(r *office.Request) { r.CloseApps, r.RemoveOld = true, office.RemoveBoth })))
	if err != nil || d.Config.CloseApps || d.Config.RemoveOld != office.RemoveNone || d.AutoInstall || d.Source != "microsoft" {
		t.Fatalf("create: %v %+v", err, d)
	}
	if d.KMSKeys["ProPlus2024Volume"] != office.GVLKs["ProPlus2024Volume"] {
		t.Errorf("the volume key of a KMS deployment is not shown: %+v", d.KMSKeys)
	}
	if _, err := s.CreateDeployment(ctx, c, acme, dep("office ltsc 2024", ScopeOrg, nil, nil, false, cfg(nil))); err == nil {
		t.Error("the same name (any case) accepted twice")
	}

	// Install now: one job for the computers that lack it, none for the one that has it, as the caller.
	res, err := s.InstallDeployment(ctx, c, d.ID, nil)
	if err != nil || res.Devices != 3-1 || res.Compliant != 1 || len(fj.got) != 1 || len(fj.got[0].DeviceIDs) != 2 {
		t.Fatalf("install now: %v %+v %+v", err, res, fj.got)
	}
	got := fj.got[0]
	if got.Manager != jobs.ManagerOffice || got.Action != "install" || !got.Unattended || got.Office.Activation.SavedFrom != d.ID.String() {
		t.Fatalf("job: %+v", got)
	}
	// One chosen computer; a computer outside the scope is refused.
	fj.got = nil
	if res, err = s.InstallDeployment(ctx, c, d.ID, []uuid.UUID{desk}); err != nil || res.Devices != 1 || fj.got[0].DeviceIDs[0] != desk {
		t.Fatalf("install on one: %v %+v", err, res)
	}
	if _, err = s.InstallDeployment(ctx, c, d.ID, []uuid.UUID{uuid.New()}); !errors.Is(err, apperr.ErrInvalid) {
		t.Fatalf("install on a stranger: %v", err)
	}
	if _, err = s.InstallDeployment(ctx, vc, d.ID, nil); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("viewer install: %v", err)
	}
	devs, err := s.DeploymentDevices(ctx, c, d.ID)
	if err != nil || len(devs) != 3 {
		t.Fatalf("devices: %v %+v", err, devs)
	}
	for _, v := range devs {
		if (v.DeviceID == brPC) != (v.Status == StatusCompliant) {
			t.Errorf("device status: %+v", v)
		}
	}

	// Auto-install is off until it is turned on: a check-in does nothing.
	fj.got = nil
	if err := s.AutoInstall(ctx, hqPC); err != nil || len(fj.got) != 0 {
		t.Fatalf("auto off: %v %+v", err, fj.got)
	}
	if d, err = s.UpdateDeployment(ctx, c, d.ID, dep("Office LTSC 2024", ScopeOrg, nil, nil, true, cfg(nil))); err != nil || !d.AutoInstall {
		t.Fatalf("turn on: %v %+v", err, d)
	}
	// A check-in installs once; the next check-in does not repeat it (back-off), and a computer that has it is left alone.
	if err := s.AutoInstall(ctx, hqPC); err != nil || len(fj.got) != 1 || fj.got[0].DeviceIDs[0] != hqPC || !fj.got[0].Unattended {
		t.Fatalf("auto on: %v %+v", err, fj.got)
	}
	if err := s.AutoInstall(ctx, hqPC); err != nil || len(fj.got) != 1 {
		t.Fatalf("repeated: %v %d jobs", err, len(fj.got))
	}
	if err := s.AutoInstall(ctx, brPC); err != nil || len(fj.got) != 1 {
		t.Fatalf("computer with Office: %v %d jobs", err, len(fj.got))
	}
	// After the back-off it tries again, and stops at the limit.
	for i := 2; i <= AutoMaxAttempts+2; i++ {
		run(`UPDATE auto_install_state SET next_attempt_at = now() - interval '1 minute' WHERE device_id = $1`, hqPC)
		if err := s.AutoInstall(ctx, hqPC); err != nil {
			t.Fatal(err)
		}
	}
	if len(fj.got) != AutoMaxAttempts {
		t.Fatalf("attempts: %d jobs, want %d", len(fj.got), AutoMaxAttempts)
	}
	// Install now starts it afresh.
	if _, err := s.InstallDeployment(ctx, c, d.ID, []uuid.UUID{hqPC}); err != nil {
		t.Fatal(err)
	}
	var n int
	_ = db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FROM auto_install_state WHERE device_id = $1`, hqPC).Scan(&n)
	})
	if n != 0 {
		t.Errorf("Install now left the engine's memory: %d rows", n)
	}

	// Inheritance: a deployment at the group stands in for the organization's for computers of that group, and one
	// that does not install on check-in is the opt-out.
	fj.got = nil
	g, err := s.CreateDeployment(ctx, c, acme, dep("Front desk: none", ScopeGroup, &hq, &front, false, cfg(func(r *office.Request) { r.Languages = []string{"de-de"} })))
	if err != nil {
		t.Fatal(err)
	}
	if err := s.AutoInstall(ctx, desk); err != nil || len(fj.got) != 0 {
		t.Fatalf("group opt-out: %v %+v", err, fj.got)
	}
	items, err := s.AutoInstallList(ctx, c, acme, &hq, &front)
	if err != nil || len(items) != 1 || items[0].ID != g.ID || items[0].Installs || items[0].Overrides != ScopeOrg || items[0].Inherited {
		t.Fatalf("group list: %v %+v", err, items)
	}
	items, err = s.AutoInstallList(ctx, c, acme, &hq, nil)
	if err != nil || len(items) != 1 || items[0].ID != d.ID || !items[0].Installs || !items[0].Inherited {
		t.Fatalf("site list: %v %+v", err, items)
	}
	if _, err := s.AutoInstallList(ctx, vc, acme, nil, nil); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("viewer list: %v", err)
	}
	// The group's own deployment, switched on, installs its choice instead.
	if _, err = s.UpdateDeployment(ctx, c, g.ID, dep("Front desk: none", ScopeGroup, &hq, &front, true, cfg(func(r *office.Request) { r.Languages = []string{"de-de"} }))); err != nil {
		t.Fatal(err)
	}
	if err := s.AutoInstall(ctx, desk); err != nil || len(fj.got) != 1 || fj.got[0].Office.Languages[0] != "de-de" {
		t.Fatalf("group install: %v %+v", err, fj.got)
	}

	// A catalog package with the switch on installs the same way, once, and a disabled policy at a site opts out.
	entry, err := s.CreateEntry(ctx, c, EntryInput{OrganizationID: acme, Name: "jq", Identifier: "jq", Source: SourceChoco})
	if err != nil {
		t.Fatal(err)
	}
	pol, err := s.CreatePolicy(ctx, c, PolicyInput{CatalogEntryID: entry.ID, Scope: ScopeOrg, Action: ActionInstall, AutoInstall: &auto})
	if err != nil || !pol.AutoInstall {
		t.Fatalf("policy: %v %+v", err, pol)
	}
	off := false
	if _, err := s.CreatePolicy(ctx, c, PolicyInput{CatalogEntryID: entry.ID, Scope: ScopeOrg, Action: ActionRemove, AutoInstall: &auto}); !errors.Is(err, apperr.ErrInvalid) {
		t.Fatalf("auto on a remove: %v", err)
	}
	fj.got = nil
	if err := s.AutoInstall(ctx, brPC); err != nil || len(fj.got) != 1 || fj.got[0].Package != "jq" || fj.got[0].Manager != jobs.ManagerChocolatey {
		t.Fatalf("package: %v %+v", err, fj.got)
	}
	// Chocolatey names cannot be seen in the inventory, so a run that succeeded is not repeated.
	job := exec(`INSERT INTO jobs (id, script_name, shell, body, body_sha256, timeout_seconds, expires_at, kind, software)
		VALUES (gen_random_uuid(), 'x', 'powershell', 'x', decode(repeat('00', 32), 'hex'), 60, now() + interval '1 day', 'software',
		jsonb_build_object('manager', 'chocolatey', 'action', 'install', 'package', 'jq')) RETURNING id`)
	exec(`INSERT INTO job_runs (job_id, organization_id, site_id, device_id, status, expires_at, finished_at, exit_code)
		VALUES ($1, $2, $3, $4, 'succeeded', now() + interval '1 day', now(), 0) RETURNING id`, job, acme, branch, brPC)
	run(`UPDATE auto_install_state SET job_id = $2, next_attempt_at = now() - interval '1 minute' WHERE device_id = $1 AND kind = 'policy'`, brPC, job)
	fj.got = nil
	if err := s.AutoInstall(ctx, brPC); err != nil || len(fj.got) != 0 {
		t.Fatalf("repeated after success: %v %+v", err, fj.got)
	}
	// Opting the branch site out of the package.
	if _, err := s.CreatePolicy(ctx, c, PolicyInput{CatalogEntryID: entry.ID, Scope: ScopeSite, SiteID: &hq, Action: ActionInstall, AutoInstall: &off}); err != nil {
		t.Fatal(err)
	}
	if err := s.AutoInstall(ctx, hqPC); err != nil {
		t.Fatal(err)
	}
	for _, j := range fj.got {
		if j.Package == "jq" {
			t.Fatalf("the site's opt-out did not stop the package: %+v", fj.got)
		}
	}

	// A deployment is removed with its memory; the audit log has the engine's decisions.
	if err := s.DeleteDeployment(ctx, c, g.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := s.GetDeployment(ctx, c, g.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("deleted deployment: %v", err)
	}
	_ = db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FROM audit_log WHERE action = 'software.autoinstall'`).Scan(&n)
	})
	if n == 0 {
		t.Error("the engine's installs are not in the audit log")
	}
}
