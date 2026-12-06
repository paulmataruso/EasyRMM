//go:build integration

package linuxfw

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"io"
	"log/slog"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type fixture struct {
	t      *testing.T
	ctx    context.Context
	db     *database.DB
	jobs   *jobs.Service
	svc    *Service
	chg    *changes.Service
	pub    ed25519.PublicKey
	acme   uuid.UUID
	hq     uuid.UUID
	globex uuid.UUID
	plant  uuid.UUID
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB}
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	f.pub = pub
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	logger := audit.New(inst.DB, time.Now)
	f.jobs = jobs.New(inst.DB, logger, jobkeys.Static(priv), 90*24*time.Hour, 30*24*time.Hour, log)
	f.svc = New(inst.DB, f.jobs, logger, log)
	f.chg = changes.New(inst.DB, f.jobs, logger, log)
	f.svc.RegisterChanges(f.chg)
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.hq = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.acme)
	f.globex = f.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	f.plant = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Plant') RETURNING id`, f.globex)
	return f
}

func (f *fixture) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, sql, args...).Scan(&id)
	}); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fixture) exec(sql string, args ...any) {
	f.t.Helper()
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(f.ctx, sql, args...)
		return err
	}); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fixture) str(sql string, args ...any) string {
	f.t.Helper()
	var s string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, sql, args...).Scan(&s)
	}); err != nil {
		f.t.Fatal(err)
	}
	return s
}

func (f *fixture) user(email string, as ...rbac.Assignment) access.Caller {
	f.t.Helper()
	id := f.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	for _, a := range as {
		var org, site *uuid.UUID
		if a.OrganizationID != uuid.Nil {
			org = &a.OrganizationID
		}
		if a.SiteID != uuid.Nil {
			site = &a.SiteID
		}
		f.exec(`INSERT INTO role_assignments (user_id, role, organization_id, site_id) VALUES ($1, $2, $3, $4)`, id, string(a.Role), org, site)
	}
	p, err := rbac.NewPrincipal(id, as)
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email})
}

func (f *fixture) device(site uuid.UUID, name, platform string) uuid.UUID {
	f.t.Helper()
	org := uuid.MustParse(f.str(`SELECT organization_id::text FROM sites WHERE id = $1`, site))
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, $3, $3, $4, $5, now(), now()) RETURNING id`, org, site, name, platform, key)
}

// begin takes a job's run on a device and starts it, as the agent does.
func (f *fixture) begin(c access.Caller, j *jobs.Job, device uuid.UUID) uuid.UUID {
	f.t.Helper()
	got, err := f.jobs.GetJob(f.ctx, c, j.ID)
	if err != nil {
		f.t.Fatal(err)
	}
	var run uuid.UUID
	for _, r := range got.Runs {
		if r.DeviceID == device {
			run = r.ID
		}
	}
	if run == uuid.Nil {
		f.t.Fatalf("no run of %s on %s", j.ID, device)
	}
	if _, err := f.jobs.Start(f.ctx, device, run); err != nil {
		f.t.Fatal(err)
	}
	return run
}

// report sends a started run's result.
func (f *fixture) report(device, run uuid.UUID, stdout string) {
	f.t.Helper()
	zero := 0
	if err := f.jobs.Result(f.ctx, device, run, agentproto.ResultRequest{
		Status: jobs.StatusSucceeded, ExitCode: &zero, Stdout: stdout,
	}); err != nil {
		f.t.Fatal(err)
	}
}

// finish runs a job on a device from start to result.
func (f *fixture) finish(c access.Caller, j *jobs.Job, device uuid.UUID, stdout string) uuid.UUID {
	f.t.Helper()
	run := f.begin(c, j, device)
	f.report(device, run, stdout)
	return run
}

func (f *fixture) runStatus(run uuid.UUID) (status, errText string) {
	f.t.Helper()
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT status, error FROM job_runs WHERE id = $1`, run).Scan(&status, &errText)
	}); err != nil {
		f.t.Fatal(err)
	}
	return
}

func result(json string) string { return "output\n" + ResultPrefix + json + "\n" }

const ufwRules = `{"action":"rules","ok":true,"error":"","message":"2 rules","backend":"ufw","layer":"","active":true,"version":"ufw 0.36","available":["ufw"],"persistent":null,"note":"",` +
	`"rules":[{"id":"22/tcp ALLOW IN Anywhere","section":"ufw","raw":"22/tcp ALLOW IN Anywhere"},{"id":"443/tcp ALLOW IN Anywhere","section":"ufw","raw":"443/tcp ALLOW IN Anywhere"}],` +
	`"chains":[{"name":"default","table":"ufw","policy":"deny (incoming)"}],"appProfiles":["OpenSSH"]}`

func wantInvalid(t *testing.T, err error, field, contains string) {
	t.Helper()
	e, ok := apperr.As(err)
	if !ok || e.Kind != apperr.KindInvalid || !strings.Contains(e.Fields[field], contains) {
		t.Fatalf("want %s error containing %q, got %v (%+v)", field, contains, err, e)
	}
}

func TestLinuxFirewall(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	viewer := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	outsider := f.user("globex@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.globex})
	lnx := f.device(f.hq, "HQ-LNX", "linux")
	win := f.device(f.hq, "HQ-WIN", "windows")
	other := f.device(f.plant, "PLANT-LNX", "linux")

	// Nothing is known before a job reports.
	st, err := f.svc.Status(f.ctx, viewer, lnx)
	if err != nil || st.Known || st.Backend != "unknown" || st.Template != nil || st.CanChange {
		t.Fatalf("before: %+v, %v", st, err)
	}
	if st, _ := f.svc.Status(f.ctx, admin, lnx); !st.CanChange {
		t.Error("an organization administrator can change the firewall")
	}
	// Only Linux, and only what the caller can see.
	if _, err := f.svc.Status(f.ctx, viewer, win); err == nil {
		t.Error("a Windows device has a Linux firewall")
	}
	if _, err := f.svc.Status(f.ctx, outsider, lnx); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's device: %v", err)
	}

	// Reading the rules: a technician may run it, a read-only user may not.
	_, err = f.svc.Start(f.ctx, viewer, lnx, Params{Action: ActionRules})
	wantInvalid(t, err, "deviceIds", "You cannot check the firewall on HQ-LNX.")
	read, err := f.svc.Start(f.ctx, tech, lnx, Params{Action: ActionRules})
	if err != nil {
		t.Fatal(err)
	}
	if read.Kind != jobs.KindLinuxFirewall || read.Shell != agentproto.ShellBash || read.Body != scriptWithRevert() || read.ScriptName != "Firewall: read rules" ||
		read.TimeoutSeconds != readTimeout {
		t.Errorf("job %+v", read)
	}
	// The agent gets EasyRMM's script, signed, with the action as argument.
	resp, err := f.jobs.Poll(f.ctx, lnx, nil)
	if err != nil || len(resp.Jobs) != 1 {
		t.Fatalf("poll %+v, %v", resp, err)
	}
	p, err := agentproto.VerifyJob(f.pub, resp.Jobs[0], lnx.String(), time.Now())
	if err != nil || p.Script != scriptWithRevert() || p.Shell != agentproto.ShellBash || !slices.Equal(p.Args, []string{"rules", "time-limit=120"}) {
		t.Errorf("payload %+v, %v", p, err)
	}
	if n := f.str(`SELECT count(*)::text FROM audit_log WHERE action = 'device.linux_firewall' AND device_id = $1`, lnx); n != "1" {
		t.Errorf("%s audit records", n)
	}

	f.finish(tech, read, lnx, result(ufwRules))
	st, err = f.svc.Status(f.ctx, viewer, lnx)
	if err != nil || !st.Known || st.Backend != "ufw" || !st.Active || st.CheckedAt == nil || !slices.Equal(st.Available, []string{"ufw"}) {
		t.Fatalf("status: %+v, %v", st, err)
	}
	rules, err := f.svc.ListRules(f.ctx, viewer, lnx)
	if err != nil || len(rules.Rules) != 2 || rules.Rules[1].ID != "443/tcp ALLOW IN Anywhere" || len(rules.Chains) != 1 ||
		!slices.Equal(rules.AppProfiles, []string{"OpenSSH"}) || rules.ListedAt == nil {
		t.Fatalf("rules: %+v, %v", rules, err)
	}

	// A result of a run that started earlier does not replace a newer one.
	older := strings.Replace(ufwRules, `"rules":[{"id":"22/tcp ALLOW IN Anywhere","section":"ufw","raw":"22/tcp ALLOW IN Anywhere"},`, `"rules":[`, 1)
	late, err := f.svc.Start(f.ctx, tech, lnx, Params{Action: ActionRules})
	if err != nil {
		t.Fatal(err)
	}
	lateRun := f.begin(tech, late, lnx)
	newer, err := f.svc.Start(f.ctx, tech, lnx, Params{Action: ActionRules})
	if err != nil {
		t.Fatal(err)
	}
	f.finish(tech, newer, lnx, result(ufwRules))
	f.report(lnx, lateRun, result(older))
	if rules, _ := f.svc.ListRules(f.ctx, viewer, lnx); len(rules.Rules) != 2 {
		t.Errorf("an older result replaced a newer one: %+v", rules.Rules)
	}
	// A status run keeps the rules.
	statusJob, err := f.svc.Start(f.ctx, tech, lnx, Params{Action: ActionStatus})
	if err != nil {
		t.Fatal(err)
	}
	f.finish(tech, statusJob, lnx, result(`{"action":"status","ok":true,"error":"","message":"","backend":"ufw","layer":"","active":true,"version":"ufw 0.37","available":["ufw","nftables"],"persistent":null,"note":""}`))
	if rules, _ := f.svc.ListRules(f.ctx, viewer, lnx); len(rules.Rules) != 2 {
		t.Errorf("a status run dropped the rules: %+v", rules.Rules)
	}
	if st, _ := f.svc.Status(f.ctx, viewer, lnx); st.Version != "ufw 0.37" || len(st.Available) != 2 {
		t.Errorf("status after status: %+v", st)
	}

	// Changing needs device.harden, and the rule is checked first.
	rule := Rule{Action: "allow", Protocol: "tcp", Port: "8443", Address: "10.0.0.0/8", Comment: "console"}
	_, err = f.svc.Start(f.ctx, tech, lnx, Params{Action: ActionRuleAdd, Rule: &rule})
	wantInvalid(t, err, "deviceIds", "You cannot change the firewall on HQ-LNX.")
	_, err = f.svc.Start(f.ctx, admin, lnx, Params{Action: ActionRuleAdd, Rule: &Rule{Action: "allow", Protocol: "tcp", Port: "99999"}})
	wantInvalid(t, err, "rule.port", "1 to 65535")
	add, err := f.svc.Start(f.ctx, admin, lnx, Params{Action: ActionRuleAdd, Rule: &rule})
	if err != nil {
		t.Fatal(err)
	}
	if add.TimeoutSeconds != changeTimeout || add.ScriptName != "Firewall: add rule" {
		t.Errorf("add job %+v", add)
	}
	args, err := f.jobs.ReadArguments(f.ctx, admin, add.ID)
	want := []string{"rule_add", "r-action=allow", "r-dir=in", "r-proto=tcp", "r-port=8443", "r-addr=10.0.0.0/8", "r-zone=", "r-comment=console", "time-limit=300"}
	if err != nil || !slices.Equal(args.Args, want) {
		t.Errorf("args %+v, %v", args, err)
	}
	audited := f.str(`SELECT details::text FROM audit_log WHERE action = 'device.linux_firewall' AND details->>'action' = 'rule_add'`)
	if !strings.Contains(audited, `"port": "8443"`) || !strings.Contains(audited, "10.0.0.0/8") {
		t.Errorf("audit %s", audited)
	}
	afterAdd := strings.Replace(ufwRules, `"action":"rules"`, `"action":"rule_add"`, 1)
	afterAdd = strings.Replace(afterAdd, `"persistent":null`, `"persistent":true`, 1)
	afterAdd = strings.Replace(afterAdd, `"appProfiles":["OpenSSH"]`, `"appProfiles":["OpenSSH","Nginx Full"]`, 1)
	f.finish(admin, add, lnx, result(afterAdd))
	if st, _ := f.svc.Status(f.ctx, viewer, lnx); st.Persistent == nil || !*st.Persistent {
		t.Errorf("persistent not kept: %+v", st)
	}
	if rules, _ := f.svc.ListRules(f.ctx, viewer, lnx); len(rules.AppProfiles) != 2 {
		t.Errorf("a change's rules are kept: %+v", rules)
	}

	rm, err := f.svc.Start(f.ctx, admin, lnx, Params{Action: ActionRuleRemove, RuleID: "443/tcp ALLOW IN Anywhere"})
	if err != nil {
		t.Fatal(err)
	}
	// A result for another action is refused, and fails the run.
	run := f.finish(admin, rm, lnx, result(ufwRules))
	if status, msg := f.runStatus(run); status != "failed" || !strings.Contains(msg, "another action") {
		t.Errorf("mismatched result: %s %q", status, msg)
	}
	// The removal opened a change of its own (the rule is not one EasyRMM added); the refused result left it armed,
	// so it is closed here, as the server's settle watcher does once the host says it knows nothing of it.
	f.exec(`UPDATE device_changes SET status = 'unknown', closed_at = now() WHERE device_id = $1 AND status = 'armed'`, lnx)
	bad, _ := f.svc.Start(f.ctx, tech, lnx, Params{Action: ActionRules})
	run = f.finish(tech, bad, lnx, "no result line\n")
	if status, msg := f.runStatus(run); status != "failed" || !strings.Contains(msg, "did not report a result") {
		t.Errorf("no result: %s %q", status, msg)
	}

	// Templates: an organization administrator makes them, anyone in the
	// organization reads them, nobody else sees them.
	in := TemplateInput{OrganizationID: f.acme, Name: "Web server", Backend: "ufw", Rules: []Rule{
		{Action: "allow", Protocol: "tcp", Port: "22", Address: "10.0.0.0/8"},
		{Action: "allow", Protocol: "tcp", Port: "443"},
	}}
	if _, err := f.svc.CreateTemplate(f.ctx, tech, in); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("technician creates: %v", err)
	}
	if _, err := f.svc.CreateTemplate(f.ctx, outsider, in); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("outsider creates: %v", err)
	}
	bad2 := in
	bad2.Backend = "pf"
	_, err = f.svc.CreateTemplate(f.ctx, admin, bad2)
	wantInvalid(t, err, "backend", "nftables")
	tmpl, err := f.svc.CreateTemplate(f.ctx, admin, in)
	if err != nil || tmpl.ID == uuid.Nil {
		t.Fatalf("create: %+v, %v", tmpl, err)
	}
	dup := in
	dup.Name = "WEB SERVER"
	if _, err := f.svc.CreateTemplate(f.ctx, admin, dup); err == nil || !strings.Contains(err.Error(), "already has") {
		t.Errorf("duplicate name: %v", err)
	}
	nft, err := f.svc.CreateTemplate(f.ctx, admin, TemplateInput{OrganizationID: f.acme, Name: "nft base", Backend: "nftables"})
	if err != nil || len(nft.Rules) != 0 {
		t.Fatalf("empty template: %+v, %v", nft, err)
	}
	globexT, err := f.svc.CreateTemplate(f.ctx, outsider, TemplateInput{OrganizationID: f.globex, Name: "Globex", Backend: "ufw"})
	if err != nil {
		t.Fatal(err)
	}
	for who, c := range map[string]access.Caller{"admin": admin, "tech": tech, "viewer": viewer} {
		list, err := f.svc.ListTemplates(f.ctx, c, uuid.Nil)
		if err != nil || len(list) != 2 || list[0].Name != "nft base" || list[1].Name != "Web server" || len(list[1].Rules) != 2 {
			t.Errorf("%s lists %+v, %v", who, list, err)
		}
	}
	if list, _ := f.svc.ListTemplates(f.ctx, outsider, uuid.Nil); len(list) != 1 || list[0].ID != globexT.ID {
		t.Errorf("outsider lists %+v", list)
	}
	if list, _ := f.svc.ListTemplates(f.ctx, admin, f.globex); len(list) != 0 {
		t.Errorf("another organization's templates: %+v", list)
	}

	// Assignment: needs device.harden, the organization's template, and the
	// device's backend.
	id := tmpl.ID
	if _, err := f.svc.AssignTemplate(f.ctx, tech, lnx, &id); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("technician assigns: %v", err)
	}
	_, err = f.svc.AssignTemplate(f.ctx, admin, lnx, &globexT.ID)
	if err == nil {
		t.Error("another organization's template assigned")
	}
	_, err = f.svc.AssignTemplate(f.ctx, admin, lnx, &nft.ID)
	wantInvalid(t, err, "templateId", "nftables; this computer uses ufw")
	_, err = f.svc.Start(f.ctx, admin, lnx, Params{Action: ActionTemplateApply, Mode: ModeCheck})
	wantInvalid(t, err, "templateId", "No firewall template")
	st, err = f.svc.AssignTemplate(f.ctx, admin, lnx, &id)
	if err != nil || st.Template == nil || st.Template.ID != id || st.Drift != nil || st.Backend != "ufw" {
		t.Fatalf("assign: %+v, %v", st, err)
	}

	// A drift check changes nothing and needs only script.run.
	check, err := f.svc.Start(f.ctx, tech, lnx, Params{Action: ActionTemplateApply, Mode: ModeCheck})
	if err != nil {
		t.Fatal(err)
	}
	args, _ = f.jobs.ReadArguments(f.ctx, tech, check.ID)
	if !slices.Equal(args.Args, []string{"template_apply", "mode=check", "backend=ufw", "t-rule=allow|in|tcp|22|10.0.0.0/8||", "t-rule=allow|in|tcp|443|||", "time-limit=120"}) {
		t.Errorf("drift args %q", args.Args)
	}
	tpl := func(mode, items, extras string) string {
		return result(`{"action":"template_apply","ok":true,"error":"","message":"","backend":"ufw","layer":"","active":true,"version":"ufw 0.37","available":["ufw"],` +
			`"persistent":null,"note":"","rules":[],"chains":[],"appProfiles":[],"template":{"mode":"` + mode + `","items":[` + items + `],"extras":[` + extras + `]}}`)
	}
	tpl2 := func(mode, tail string) string {
		return result(`{"action":"template_apply","ok":true,"error":"","message":"","backend":"ufw","layer":"","active":true,"version":"ufw 0.37","available":["ufw"],` +
			`"persistent":null,"note":"","rules":[],"chains":[],"appProfiles":[],"template":{"mode":"` + mode + `","items":[{"index":0,"present":true},{"index":1,"present":true}],` + tail + `}}`)
	}
	finishMode := func(c access.Caller, device uuid.UUID, mode, tail string) uuid.UUID {
		j, err := f.svc.Start(f.ctx, c, device, Params{Action: ActionTemplateApply, Mode: mode})
		if err != nil {
			t.Fatal(err)
		}
		return f.finish(c, j, device, tpl2(mode, tail))
	}
	f.finish(tech, check, lnx, tpl("check", `{"index":0,"present":true},{"index":1,"present":false}`, ``))
	st, _ = f.svc.Status(f.ctx, viewer, lnx)
	if st.Drift == nil || st.Drift.Status != "drifted" || st.Drift.Missing != 1 || len(st.Drift.Items) != 2 || st.Drift.Items[1].Present {
		t.Fatalf("drift: %+v", st.Drift)
	}
	// Applying needs device.harden; its result puts the device in step.
	_, err = f.svc.Start(f.ctx, tech, lnx, Params{Action: ActionTemplateApply, Mode: ModeApply})
	wantInvalid(t, err, "deviceIds", "You cannot change the firewall")
	apply, err := f.svc.Start(f.ctx, admin, lnx, Params{Action: ActionTemplateApply, Mode: ModeApply})
	if err != nil || apply.ScriptName != "Firewall: apply template" {
		t.Fatalf("apply: %+v, %v", apply, err)
	}
	f.finish(admin, apply, lnx, tpl("apply", `{"index":0,"present":true},{"index":1,"present":true}`, ``))
	if st, _ = f.svc.Status(f.ctx, viewer, lnx); st.Drift == nil || st.Drift.Status != "in_sync" || st.Drift.Missing != 0 {
		t.Errorf("after apply: %+v", st.Drift)
	}
	// An extra rule is drift too.
	again, _ := f.svc.Start(f.ctx, tech, lnx, Params{Action: ActionTemplateApply, Mode: ModeCheck})
	f.finish(tech, again, lnx, tpl("check", `{"index":0,"present":true},{"index":1,"present":true}`, `"0123456789ab"`))
	if st, _ = f.svc.Status(f.ctx, viewer, lnx); st.Drift.Status != "drifted" || len(st.Drift.Extras) != 1 {
		t.Errorf("extras: %+v", st.Drift)
	}
	// Removing the extras (ADR-0090): nothing runs without a preview, the computer's name, a key the preview
	// lists as removable, and device.harden; the removal is a job with its revert, and keeping it clears the deadline.
	extra := func(keys ...string) []string { return keys }
	_, err = f.svc.Prune(f.ctx, admin, lnx, "HQ-LNX", extra("0123456789ab"))
	if e, ok := apperr.As(err); !ok || e.Code != "preview_required" {
		t.Fatalf("a removal with no preview: %v", err)
	}
	finishMode(tech, lnx, ModePreview, `"extras":["0123456789ab","bbbbbbbbbbbb"],"extraRules":[`+
		`{"key":"0123456789ab","raw":"-A INPUT -p tcp --dport 8443 -j ACCEPT","kept":""},`+
		`{"key":"bbbbbbbbbbbb","raw":"-A INPUT -i lo -j ACCEPT","kept":"It allows loopback traffic."}],"revertSeconds":0`)
	st, _ = f.svc.Status(f.ctx, viewer, lnx)
	if st.Drift.PreviewedAt == nil || len(st.Drift.ExtraRules) != 2 || st.Drift.ExtraRules[1].Kept == "" {
		t.Fatalf("preview not kept: %+v", st.Drift)
	}
	_, err = f.svc.Prune(f.ctx, admin, lnx, "not the name", extra("0123456789ab"))
	wantInvalid(t, err, "confirm", "Type the computer's name")
	_, err = f.svc.Prune(f.ctx, admin, lnx, "HQ-LNX", extra("bbbbbbbbbbbb"))
	wantInvalid(t, err, "keys", "must stay")
	_, err = f.svc.Prune(f.ctx, admin, lnx, "HQ-LNX", extra("cccccccccccc"))
	wantInvalid(t, err, "keys", "not in the preview")
	_, err = f.svc.Prune(f.ctx, admin, lnx, "HQ-LNX", nil)
	wantInvalid(t, err, "keys", "Choose the rules")
	_, err = f.svc.Prune(f.ctx, tech, lnx, "hq-lnx", extra("0123456789ab"))
	wantInvalid(t, err, "deviceIds", "You cannot change the firewall")
	removal, err := f.svc.Prune(f.ctx, admin, lnx, " hq-lnx ", extra("0123456789ab"))
	if err != nil || removal.ScriptName != "Firewall: remove extra rules" {
		t.Fatalf("the removal: %+v, %v", removal, err)
	}
	args, _ = f.jobs.ReadArguments(f.ctx, admin, removal.ID)
	if !slices.Contains(args.Args, "mode=prune") || !slices.Contains(args.Args, "x-key=0123456789ab") || !slices.Contains(args.Args, "window=90") {
		t.Errorf("removal args %q", args.Args)
	}
	var pruneOp string
	for _, a := range args.Args {
		if v, ok := strings.CutPrefix(a, "op="); ok {
			pruneOp = v
		}
	}
	if _, err := uuid.Parse(pruneOp); err != nil {
		t.Fatalf("the removal carries no operation ID: %q", args.Args)
	}
	pruned := tpl2("prune", `"extras":["bbbbbbbbbbbb"],"extraRules":[{"key":"bbbbbbbbbbbb","raw":"-A INPUT -i lo -j ACCEPT","kept":"It allows loopback traffic."}],"revertSeconds":90`)
	pruned = strings.Replace(pruned, `"template":{`, `"change":{"opId":"`+pruneOp+`","state":"armed","deadline":"","detail":""},"template":{`, 1)
	f.finish(admin, removal, lnx, pruned)
	if got := f.str(`SELECT status FROM device_changes WHERE id = $1`, pruneOp); got != "armed" {
		t.Errorf("the removal's change is %s, not armed", got)
	}
	st, _ = f.svc.Status(f.ctx, viewer, lnx)
	if st.Drift.RevertDeadline == nil || st.Drift.PreviewedAt != nil || len(st.Drift.Extras) != 1 {
		t.Fatalf("after the removal: %+v", st.Drift)
	}
	// The preview is spent: another removal needs a new one.
	_, err = f.svc.Prune(f.ctx, admin, lnx, "HQ-LNX", extra("0123456789ab"))
	if e, ok := apperr.As(err); !ok || e.Code != "preview_required" {
		t.Errorf("a second removal on a spent preview: %v", err)
	}
	keep, err := f.svc.Start(f.ctx, admin, lnx, Params{Action: ActionTemplateApply, Mode: ModeKeep})
	if err != nil || keep.ScriptName != "Firewall: keep the change" {
		t.Fatalf("keep: %+v, %v", keep, err)
	}
	f.finish(admin, keep, lnx, result(`{"action":"change_keep","ok":true,"error":"","message":"","backend":"ufw","layer":"","active":true,"version":"ufw 0.37","available":["ufw"],"persistent":null,"note":"",`+
		`"change":{"opId":"`+pruneOp+`","state":"kept","deadline":"","detail":""}}`))
	if got := f.str(`SELECT status FROM device_changes WHERE id = $1`, pruneOp); got != "kept" {
		t.Errorf("the removal's change is %s, not kept", got)
	}
	if st, _ = f.svc.Status(f.ctx, viewer, lnx); st.Drift.RevertDeadline != nil {
		t.Errorf("the deadline survives a keep: %+v", st.Drift)
	}
	// Taking the template away clears the comparison.
	if st, err = f.svc.AssignTemplate(f.ctx, admin, lnx, nil); err != nil || st.Template != nil || st.Drift != nil {
		t.Errorf("unassign: %+v, %v", st, err)
	}

	// Row-level security: a device of another organization is invisible
	// to the snapshot tables, whatever the service asks.
	if err := f.db.ReadTx(f.ctx, outsider.Scope, func(tx pgx.Tx) error {
		var n int
		if err := tx.QueryRow(f.ctx, `SELECT count(*) FROM linux_firewall_snapshots`).Scan(&n); err != nil {
			return err
		}
		if n != 0 {
			t.Errorf("outsider sees %d snapshots", n)
		}
		if err := tx.QueryRow(f.ctx, `SELECT count(*) FROM linux_firewall_templates WHERE organization_id = $1`, f.acme).Scan(&n); err != nil {
			return err
		}
		if n != 0 {
			t.Errorf("outsider sees %d of Acme's templates", n)
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	// The runtime role cannot write a snapshot with a user's scope.
	if err := f.db.InTx(f.ctx, admin.Scope, func(tx pgx.Tx) error {
		_, err := tx.Exec(f.ctx, `INSERT INTO linux_firewall_snapshots (device_id) VALUES ($1)`, other)
		return err
	}); err == nil {
		t.Error("a user's scope wrote a snapshot")
	}
	// An organization's administrator cannot write another's template.
	if err := f.db.InTx(f.ctx, outsider.Scope, func(tx pgx.Tx) error {
		_, err := tx.Exec(f.ctx, `INSERT INTO linux_firewall_templates (organization_id, name, backend, rules) VALUES ($1, 'x', 'ufw', '[]')`, f.acme)
		return err
	}); err == nil {
		t.Error("another organization's template written")
	}
	// Removing a device removes its firewall state.
	f.exec(`DELETE FROM devices WHERE id = $1`, lnx)
	if n := f.str(`SELECT count(*)::text FROM linux_firewall_snapshots WHERE device_id = $1`, lnx); n != "0" {
		t.Errorf("%s snapshots of a removed device", n)
	}
}

// nftRules is a computer's rules as the script lists them: one rule EasyRMM added, one a person added, and one
// the form cannot show.
const nftRules = `{"action":"rules","ok":true,"error":"","message":"3 rules","backend":"nftables","layer":"nftables","active":true,"version":"nftables v1.0.9","available":["nftables"],"persistent":null,"note":"",` +
	`"rules":[` +
	`{"id":"inet easyrmm_fw input 4 aaaaaaaaaaaa","section":"inet easyrmm_fw input","raw":"tcp dport 8443 accept comment \"easyrmm:0123456789ab web\""},` +
	`{"id":"inet filter input 7 bbbbbbbbbbbb","section":"inet filter input","raw":"ip saddr 10.0.0.0/8 tcp dport 3306 accept"},` +
	`{"id":"inet filter input 8 cccccccccccc","section":"inet filter input","raw":"ct state established,related accept"}],` +
	`"chains":[],"appProfiles":[],"zones":[{"name":"public","default":true,"active":true}],"services":["ssh"],` +
	`"interfaces":[{"name":"ens192","state":"up","addresses":["10.0.0.5/24"]}],"sshPorts":["22","2222"]}`

func argOf(args []string, prefix string) string {
	for _, a := range args {
		if v, ok := strings.CutPrefix(a, prefix); ok {
			return v
		}
	}
	return ""
}

// Editing rules (ADR-0101): the list says what the form can show and who owns a rule; changing a rule that is not
// EasyRMM's opens a change that goes back by itself; every write waits while a change is open; a refusal on the
// computer closes the change that was opened for it.
func TestLinuxFirewallRuleEditing(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	lnx := f.device(f.hq, "HQ-LNX", "linux")
	f.finish(admin, mustStart(t, f, admin, lnx, Params{Action: ActionRules}), lnx, result(nftRules))

	rules, err := f.svc.ListRules(f.ctx, admin, lnx)
	if err != nil || len(rules.Rules) != 3 || len(rules.Zones) != 1 || !rules.Zones[0].Default || !slices.Equal(rules.Services, []string{"ssh"}) ||
		len(rules.Interfaces) != 1 || rules.Interfaces[0].Name != "ens192" || !slices.Equal(rules.SSHPorts, []string{"22", "2222"}) {
		t.Fatalf("rules and choices: %+v, %v", rules, err)
	}
	ours, theirs, shape := rules.Rules[0], rules.Rules[1], rules.Rules[2]
	if !ours.Editable || ours.Owner != OwnerEasyRMM || ours.Fields == nil || ours.Fields.Port != "8443" || ours.Fields.Comment != "web" {
		t.Errorf("our rule: %+v", ours)
	}
	if !theirs.Editable || theirs.Owner != OwnerOther || theirs.Fields.Address != "10.0.0.0/8" {
		t.Errorf("their rule: %+v", theirs)
	}
	if shape.Editable || shape.Why == "" {
		t.Errorf("a rule the form cannot show: %+v", shape)
	}

	// Changing a rule: the computer's name, a rule the form can show, and a change.
	edit := *theirs.Fields
	edit.Port = "3307"
	wrong := func(p Params) error {
		_, err := f.svc.Start(f.ctx, admin, lnx, p)
		return err
	}
	if _, err := f.svc.Replace(f.ctx, admin, lnx, theirs.ID, "not it", uuid.Nil, edit); err == nil {
		t.Error("a replace without the computer's name")
	}
	if e, ok := apperr.As(wrong(Params{Action: ActionRuleReplace, RuleID: shape.ID, Rule: &edit})); !ok || e.Code != "not_editable" {
		t.Errorf("a rule the form cannot show: %v", e)
	}
	same := *theirs.Fields
	wantInvalid(t, wrong(Params{Action: ActionRuleReplace, RuleID: theirs.ID, Rule: &same}), "rule", "Nothing was changed")

	// Our own rule: no change is opened, and it is a gated write.
	own, err := f.svc.Replace(f.ctx, admin, lnx, ours.ID, "hq-lnx", uuid.Nil, Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "8444", Comment: "web"})
	if err != nil {
		t.Fatal(err)
	}
	ownArgs, _ := f.jobs.ReadArguments(f.ctx, admin, own.ID)
	if ownArgs.Args[0] != "rule_replace" || argOf(ownArgs.Args, "id=") != ours.ID || argOf(ownArgs.Args, "r-port=") != "8444" || argOf(ownArgs.Args, "op=") != "" {
		t.Errorf("own replace args %q", ownArgs.Args)
	}
	if n := f.str(`SELECT count(*)::text FROM device_changes WHERE device_id = $1`, lnx); n != "0" {
		t.Errorf("a change of EasyRMM's own rule opened %s changes", n)
	}

	// A rule someone else made: a 3-minute change, armed on the computer, kept by the server on a round trip.
	op := uuid.New()
	job, err := f.svc.Replace(f.ctx, admin, lnx, theirs.ID, "HQ-LNX", op, edit)
	if err != nil {
		t.Fatal(err)
	}
	args, _ := f.jobs.ReadArguments(f.ctx, admin, job.ID)
	if argOf(args.Args, "op=") != op.String() || argOf(args.Args, "window=") != "180" || argOf(args.Args, "r-port=") != "3307" || argOf(args.Args, "r-addr=") != "10.0.0.0/8" {
		t.Errorf("foreign replace args %q", args.Args)
	}
	if got := f.str(`SELECT module || ' ' || kind || ' ' || status || ' ' || window_seconds FROM device_changes WHERE id = $1`, op); got != "linux_firewall_rule roundtrip armed 180" {
		t.Errorf("the change: %s", got)
	}
	// Every write waits while the change is open; reads do not.
	e, ok := apperr.As(wrong(Params{Action: ActionRuleAdd, Rule: &Rule{Action: "allow", Protocol: "tcp", Port: "9000"}}))
	if !ok || e.Code != changes.CodeRevertPending {
		t.Errorf("a write during a change: %v", e)
	}
	if err := wrong(Params{Action: ActionRules}); err != nil {
		t.Errorf("a read during a change: %v", err)
	}
	// The computer refuses (a rule that something depends on): the change closes and the run says why.
	refusal := `{"action":"rule_replace","ok":false,"error":"That rule cannot be changed that way.","code":"needed_rule","message":"","backend":"nftables","layer":"nftables","active":true,"version":"nftables v1.0.9","available":["nftables"],"persistent":null,"note":""}`
	f.finish(admin, job, lnx, result(refusal))
	if got := f.str(`SELECT status FROM device_changes WHERE id = $1`, op); got != "refused" {
		t.Errorf("after the refusal the change is %s", got)
	}
	if err := wrong(Params{Action: ActionRuleAdd, Rule: &Rule{Action: "allow", Protocol: "tcp", Port: "9000"}}); err != nil {
		t.Errorf("the computer is still held after the refusal: %v", err)
	}

	// A removal of a rule someone else made opens a change in the same way, and so does the removal of a rule the
	// list does not show (the careful case).
	rm, err := f.svc.Start(f.ctx, admin, lnx, Params{Action: ActionRuleRemove, RuleID: "inet filter input 99 dddddddddddd"})
	if err != nil {
		t.Fatal(err)
	}
	rmArgs, _ := f.jobs.ReadArguments(f.ctx, admin, rm.ID)
	rmOp := uuid.MustParse(argOf(rmArgs.Args, "op="))
	if argOf(rmArgs.Args, "window=") != "180" {
		t.Errorf("foreign removal args %q", rmArgs.Args)
	}
	// The computer arms it and says when it goes back; the server keeps it by a round trip, and a person may put it
	// back at once. Both are jobs of this module that end the change.
	deadline := time.Now().Add(3 * time.Minute).UTC().Format(time.RFC3339)
	armed := `{"action":"rule_remove","ok":true,"error":"","message":"Rule removed.","backend":"nftables","layer":"nftables","active":true,"version":"nftables v1.0.9","available":["nftables"],"persistent":null,"note":"",` +
		`"rules":[],"chains":[],"appProfiles":[],"change":{"opId":"` + rmOp.String() + `","state":"armed","deadline":"` + deadline + `","detail":""}}`
	f.finish(admin, rm, lnx, result(armed))
	if got := f.str(`SELECT status || ' ' || (host_deadline IS NOT NULL)::text FROM device_changes WHERE id = $1`, rmOp); got != "armed true" {
		t.Errorf("the armed change: %s", got)
	}
	_, revert, err := f.chg.Revert(f.ctx, admin, lnx, rmOp)
	if err != nil || revert == nil {
		t.Fatalf("revert: %v", err)
	}
	revArgs, _ := f.jobs.ReadArguments(f.ctx, admin, revert.ID)
	if revArgs.Args[0] != "change_revert" || argOf(revArgs.Args, "op=") != rmOp.String() {
		t.Errorf("revert args %q", revArgs.Args)
	}
	f.finish(admin, revert, lnx, result(`{"action":"change_revert","ok":true,"error":"","message":"","backend":"nftables","layer":"nftables","active":true,"version":"nftables v1.0.9","available":["nftables"],"persistent":null,"note":"",`+
		`"change":{"opId":"`+rmOp.String()+`","state":"reverted","deadline":"","detail":""}}`))
	if got := f.str(`SELECT status FROM device_changes WHERE id = $1`, rmOp); got != "reverted" {
		t.Errorf("after the revert: %s", got)
	}
	// A change the server has not heard of again is read by a job of its module: this one is armed and due.
	op3 := uuid.New()
	third, err := f.svc.Replace(f.ctx, admin, lnx, theirs.ID, "hq-lnx", op3, edit)
	if err != nil {
		t.Fatal(err)
	}
	f.finish(admin, third, lnx, result(strings.Replace(armed, rmOp.String(), op3.String(), 1)))
	f.exec(`UPDATE device_changes SET next_check_at = now() - interval '1 minute' WHERE id = $1`, op3)
	f.chg.Process(f.ctx)
	if n := f.str(`SELECT count(*)::text FROM jobs WHERE script_name = 'Firewall: read the change'`); n != "1" {
		t.Errorf("%s status jobs", n)
	}
	// Keeping when nothing is waiting is said so; a keep or revert is a job of the change, never a write of the rules.
	_, err = f.svc.Start(f.ctx, admin, lnx, Params{Action: ActionTemplateApply, Mode: ModeKeep})
	if e, ok := apperr.As(err); !ok || e.Code != "nothing_to_keep" {
		t.Errorf("keep with nothing open: %v", err)
	}
	if e, ok := apperr.As(wrong(Params{Action: ActionChangeKeep, OpID: rmOp})); !ok || e.Kind != apperr.KindInvalid {
		t.Errorf("a keep sent straight to Start: %v", e)
	}
}

func mustStart(t *testing.T, f *fixture, c access.Caller, device uuid.UUID, p Params) *jobs.Job {
	t.Helper()
	j, err := f.svc.Start(f.ctx, c, device, p)
	if err != nil {
		t.Fatal(err)
	}
	return j
}
