//go:build integration

package winutil

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type fixture struct {
	t    *testing.T
	ctx  context.Context
	db   *database.DB
	jobs *jobs.Service
	svc  *Service
	acme uuid.UUID
	hq   uuid.UUID
	oth  uuid.UUID
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB}
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	logger := audit.New(inst.DB, time.Now)
	f.jobs = jobs.New(inst.DB, logger, jobkeys.Static(priv), 90*24*time.Hour, 30*24*time.Hour, log)
	f.svc = New(inst.DB, f.jobs, mustLoad(t))
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.hq = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.acme)
	f.oth = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, f.acme)
	return f
}

func (f *fixture) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) }); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fixture) exec(sql string, args ...any) {
	f.t.Helper()
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(f.ctx, sql, args...); return err }); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fixture) count(sql string, args ...any) int {
	f.t.Helper()
	var n int
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&n) }); err != nil {
		f.t.Fatal(err)
	}
	return n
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

func (f *fixture) device(site uuid.UUID, name, platform, os string) uuid.UUID {
	f.t.Helper()
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, os_description, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ((SELECT organization_id FROM sites WHERE id = $1), $1, $2, $2, $3, $4, $5, now(), now()) RETURNING id`, site, name, platform, os, key)
}

// finish ends the run of the device's open winutil job with the output, and records it as the server does.
func (f *fixture) finish(job *jobs.Job, device uuid.UUID, stdout string) error {
	f.t.Helper()
	return f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		var pl json.RawMessage
		if err := tx.QueryRow(f.ctx, `SELECT native FROM jobs WHERE id = $1`, job.ID).Scan(&pl); err != nil {
			return err
		}
		return f.svc.record(f.ctx, tx, jobs.NativeResult{Device: device, Job: job.ID, Payload: pl, Stdout: stdout})
	})
}

func resultLine(action string, items ...string) string {
	return "output\n" + ResultPrefix + `{"ok":true,"action":"` + action + `","catalog":"x","items":[` + strings.Join(items, ",") + `]}` + "\n"
}

func (f *fixture) closeRuns(device uuid.UUID) {
	f.exec(`UPDATE job_runs SET status = 'succeeded', finished_at = now() WHERE device_id = $1`, device)
}

func TestRunNeedsPermissionAndAgreement(t *testing.T) {
	f := newFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	viewer := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	win := f.device(f.hq, "HQ-WIN", "windows", "Microsoft Windows 11 Pro")
	lnx := f.device(f.hq, "HQ-LNX", "linux", "Ubuntu 24.04")
	branch := f.device(f.oth, "BR-WIN", "windows", "Microsoft Windows 11 Pro")
	in := RunInput{Action: ActionApply, Items: []Selection{{Key: "WPFToggleShowExt"}}, Confirm: Confirmation{Agreed: true}}

	for _, c := range []access.Caller{tech, viewer} {
		if _, err := f.svc.Run(f.ctx, c, win, in); !errors.Is(err, apperr.ErrForbidden) && !errors.Is(err, apperr.ErrNotFound) {
			t.Errorf("without winutil.run: %v", err)
		}
	}
	if _, err := f.svc.Run(f.ctx, siteAdmin, branch, in); err == nil {
		t.Error("a site administrator ran an item at another site")
	}
	if _, err := f.svc.Run(f.ctx, siteAdmin, lnx, in); err == nil {
		t.Error("an item ran on a Linux computer")
	}
	// The agreement is required for a change, not for a check.
	no := in
	no.Confirm = Confirmation{}
	if _, err := f.svc.Run(f.ctx, siteAdmin, win, no); err == nil {
		t.Error("an apply without the agreement")
	}
	if n := f.count(`SELECT count(*) FROM jobs WHERE kind = 'winutil'`); n != 0 {
		t.Fatalf("%d jobs after the refusals", n)
	}

	job, err := f.svc.Run(f.ctx, siteAdmin, win, in)
	if err != nil {
		t.Fatal(err)
	}
	if len(job.Runs) != 1 || !strings.HasPrefix(job.ScriptName, "WinUtil: apply ") {
		t.Errorf("job: %+v", job)
	}
	// The body is the signed request and the runner; the audit record names what was asked and the body's hash.
	var body string
	var pl json.RawMessage
	f.read(`SELECT body, native FROM jobs WHERE id = $1`, []any{job.ID}, &body, &pl)
	first, _, _ := strings.Cut(body, "\n")
	if !strings.HasPrefix(first, "$EasyRmmRequest = '") || !strings.Contains(body, "function Invoke-WinUtilRunner") {
		t.Errorf("body starts %.60q", body)
	}
	raw, _ := base64.StdEncoding.DecodeString(strings.TrimSuffix(strings.TrimPrefix(first, "$EasyRmmRequest = '"), "'"))
	if !strings.Contains(string(raw), `"WPFToggleShowExt"`) {
		t.Errorf("request %s", raw)
	}
	var det string
	f.read(`SELECT details::text FROM audit_log WHERE action = $1`, []any{AuditAction}, &det)
	for _, want := range []string{`"action": "apply"`, `WPFToggleShowExt`, `requestSha256`, `"catalog"`} {
		if !strings.Contains(det, want) {
			t.Errorf("audit details lack %s: %s", want, det)
		}
	}

	// One change at a time on a computer.
	if _, err := f.svc.Run(f.ctx, siteAdmin, win, in); !isConflict(err, "winutil_busy") {
		t.Errorf("a second run while one is open: %v", err)
	}
	st, err := f.svc.State(f.ctx, siteAdmin, win)
	if err != nil || !st.Busy || st.Server {
		t.Errorf("state: %+v %v", st, err)
	}
	f.closeRuns(win)
	if _, err := f.svc.Run(f.ctx, siteAdmin, win, RunInput{Action: ActionCheck, Items: []Selection{{Key: "WPFToggleShowExt"}}}); err != nil {
		t.Errorf("a check needs no agreement: %v", err)
	}
	// A viewer sees the state but cannot ask; a technician sees it too.
	f.closeRuns(win)
	if st, err := f.svc.State(f.ctx, viewer, win); err != nil || st.Busy {
		t.Errorf("viewer state: %+v %v", st, err)
	}
	if _, err := f.svc.State(f.ctx, siteAdmin, lnx); err == nil {
		t.Error("the state of a Linux computer was served")
	}
}

func isConflict(err error, code string) bool {
	var ae *apperr.Error
	return errors.As(err, &ae) && ae.Code == code
}

func (f *fixture) read(sql string, args []any, dest ...any) {
	f.t.Helper()
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(dest...) }); err != nil {
		f.t.Fatal(err)
	}
}

func TestDangerousItemsNeedTheComputersName(t *testing.T) {
	f := newFixture(t)
	sa := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	win := f.device(f.hq, "HQ-WIN", "windows", "Microsoft Windows 11 Pro")
	in := RunInput{Action: ActionApply, Items: []Selection{{Key: "WPFTweaksRemoveEdge"}}, Confirm: Confirmation{Agreed: true}}
	if _, err := f.svc.Run(f.ctx, sa, win, in); err == nil {
		t.Fatal("Edge was removed without the name")
	}
	in.Confirm.Typed = "hq-win "
	if _, err := f.svc.Run(f.ctx, sa, win, in); err != nil {
		t.Errorf("with the name typed: %v", err)
	}
}

func TestServersAreOfferedTheReducedSet(t *testing.T) {
	f := newFixture(t)
	sa := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	srv := f.device(f.hq, "HQ-SRV", "windows", "Microsoft Windows Server 2025 Standard")
	consumer := RunInput{Action: ActionApply, Items: []Selection{{Key: "WPFToggleDarkMode"}}, Confirm: Confirmation{Agreed: true}}
	if _, err := f.svc.Run(f.ctx, sa, srv, consumer); err == nil {
		t.Error("a consumer toggle was applied to a server")
	}
	feature := RunInput{Action: ActionApply, Items: []Selection{{Key: "WPFFeatureshyperv"}}, Confirm: Confirmation{Agreed: true}}
	if _, err := f.svc.Run(f.ctx, sa, srv, feature); err != nil {
		t.Errorf("a feature on a server: %v", err)
	}
	if st, err := f.svc.State(f.ctx, sa, srv); err != nil || !st.Server {
		t.Errorf("state: %+v %v", st, err)
	}
}

// What a result leaves: the original values the first apply kept survive a second apply, an undo clears them, and a failed
// apply that changed something is offered an undo.
func TestResultsAreKept(t *testing.T) {
	f := newFixture(t)
	sa := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	win := f.device(f.hq, "HQ-WIN", "windows", "Microsoft Windows 11 Pro")
	run := func(action string, keys ...string) *jobs.Job {
		t.Helper()
		f.closeRuns(win)
		var sel []Selection
		for _, k := range keys {
			sel = append(sel, Selection{Key: k})
		}
		j, err := f.svc.Run(f.ctx, sa, win, RunInput{Action: action, Items: sel, Confirm: Confirmation{Agreed: true}})
		if err != nil {
			t.Fatal(err)
		}
		return j
	}
	row := func(key string) (state string, applied bool, saved string, last string) {
		var s *string
		f.read(`SELECT state, applied, saved::text, last_action FROM device_winutil_items WHERE device_id = $1 AND item_key = $2`, []any{win, key}, &state, &applied, &s, &last)
		if s != nil {
			saved = *s
		}
		return
	}

	j := run(ActionApply, "WPFToggleShowExt", "WPFToggleHiddenFiles")
	if err := f.finish(j, win, resultLine("apply",
		`{"key":"WPFToggleShowExt","state":"on","saved":[{"k":"r","s":"S-1","p":"HKEY_USERS\\S-1\\x","n":"HideFileExt","x":true,"t":"DWord","v":"1"}]}`,
		`{"key":"WPFToggleHiddenFiles","state":"failed","message":"access denied","saved":[{"k":"r","s":"M","p":"p","n":"Hidden","x":false}]}`)); err != nil {
		t.Fatal(err)
	}
	if s, a, saved, last := row("WPFToggleShowExt"); s != "on" || !a || !strings.Contains(saved, "HideFileExt") || last != "apply" {
		t.Errorf("show ext: %s %v %s %s", s, a, saved, last)
	}
	if s, a, _, _ := row("WPFToggleHiddenFiles"); s != "failed" || !a {
		t.Errorf("a failed apply that changed something is offered an undo: %s %v", s, a)
	}
	// Applying again must not replace what the computer held with what the first apply set.
	j = run(ActionApply, "WPFToggleShowExt")
	if err := f.finish(j, win, resultLine("apply", `{"key":"WPFToggleShowExt","state":"on","saved":[{"k":"r","n":"HideFileExt","x":true,"t":"DWord","v":"0"}]}`)); err != nil {
		t.Fatal(err)
	}
	if _, _, saved, _ := row("WPFToggleShowExt"); !strings.Contains(saved, `"v": "1"`) {
		t.Errorf("the original values were overwritten: %s", saved)
	}
	// The undo is given what was kept.
	j = run(ActionUndo, "WPFToggleShowExt")
	var body string
	f.read(`SELECT body FROM jobs WHERE id = $1`, []any{j.ID}, &body)
	first, _, _ := strings.Cut(body, "\n")
	raw, _ := base64.StdEncoding.DecodeString(strings.TrimSuffix(strings.TrimPrefix(first, "$EasyRmmRequest = '"), "'"))
	if !strings.Contains(string(raw), "HideFileExt") || !strings.Contains(string(raw), `"saved"`) {
		t.Errorf("the undo request lacks the kept values: %s", raw)
	}
	if err := f.finish(j, win, resultLine("undo", `{"key":"WPFToggleShowExt","state":"off"}`)); err != nil {
		t.Fatal(err)
	}
	if s, a, saved, last := row("WPFToggleShowExt"); s != "off" || a || saved != "" || last != "undo" {
		t.Errorf("after undo: %s %v %q %s", s, a, saved, last)
	}

	// A check keeps the state and leaves "applied" alone; combo probes become one row with the setting that read as on.
	j = run(ActionCheck, "WPFchangedns", "WPFToggleHiddenFiles")
	if err := f.finish(j, win, resultLine("check",
		`{"key":"WPFchangedns#Default","state":"off","choice":"Default"}`,
		`{"key":"WPFchangedns#Google","state":"on","choice":"Google"}`,
		`{"key":"WPFToggleHiddenFiles","state":"mixed"}`)); err != nil {
		t.Fatal(err)
	}
	var choice string
	f.read(`SELECT choice FROM device_winutil_items WHERE device_id = $1 AND item_key = 'WPFchangedns'`, []any{win}, &choice)
	if choice != "Google" {
		t.Errorf("dns choice %q", choice)
	}
	if s, a, _, last := row("WPFToggleHiddenFiles"); s != "mixed" || !a || last != "check" {
		t.Errorf("a check changes what is applied: %s %v %s", s, a, last)
	}
	st, err := f.svc.State(f.ctx, sa, win)
	if err != nil || len(st.Items) != 3 {
		t.Errorf("state: %+v %v", st, err)
	}

	// A result that cannot be used fails the run, with the reason.
	j = run(ActionCheck, "WPFToggleShowExt")
	for name, out := range map[string]string{
		"no result line":   "nothing",
		"another action":   resultLine("apply", `{"key":"WPFToggleShowExt","state":"on"}`),
		"an unasked item":  resultLine("check", `{"key":"WPFToggleHiddenFiles","state":"on"}`),
		"an unknown state": resultLine("check", `{"key":"WPFToggleShowExt","state":"maybe"}`),
	} {
		err := f.finish(j, win, out)
		var refused jobs.RefusedResult
		if !errors.As(err, &refused) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestDeletingTheDeviceDeletesItsItems(t *testing.T) {
	f := newFixture(t)
	sa := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	other := f.user("other@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.oth})
	win := f.device(f.hq, "HQ-WIN", "windows", "Microsoft Windows 11 Pro")
	j, err := f.svc.Run(f.ctx, sa, win, RunInput{Action: ActionCheck, Items: []Selection{{Key: "WPFToggleShowExt"}}})
	if err != nil {
		t.Fatal(err)
	}
	if err := f.finish(j, win, resultLine("check", `{"key":"WPFToggleShowExt","state":"on"}`)); err != nil {
		t.Fatal(err)
	}
	// Row level security: another site's administrator sees nothing of it.
	if _, err := f.svc.State(f.ctx, other, win); err == nil {
		t.Error("another site read a computer's state")
	}
	var n int
	if err := f.db.ReadTx(f.ctx, other.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM device_winutil_items`).Scan(&n)
	}); err != nil || n != 0 {
		t.Errorf("rows visible at another site: %d %v", n, err)
	}
	f.exec(`DELETE FROM devices WHERE id = $1`, win)
	if n := f.count(`SELECT count(*) FROM device_winutil_items`); n != 0 {
		t.Errorf("%d rows left", n)
	}
}

func TestInstallAppsUsesThePackageJobs(t *testing.T) {
	f := newFixture(t)
	sa := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	win := f.device(f.hq, "HQ-WIN", "windows", "Microsoft Windows 11 Pro")
	lnx := f.device(f.hq, "HQ-LNX", "linux", "Ubuntu 24.04")
	js, err := f.svc.InstallApps(f.ctx, tech, win, AppsInput{Manager: "winget", Apps: []string{"7zip", "7zip", "firefox"}})
	if err != nil || len(js) != 2 {
		t.Fatalf("%v %v", js, err)
	}
	if n := f.count(`SELECT count(*) FROM jobs WHERE kind = 'software' AND software->>'manager' = 'winget' AND software->>'action' = 'install'`); n != 2 {
		t.Errorf("%d software jobs", n)
	}
	var pkgs []string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(f.ctx, `SELECT software->>'package' FROM jobs WHERE kind = 'software' ORDER BY 1`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var p string
			if err := rows.Scan(&p); err != nil {
				return err
			}
			pkgs = append(pkgs, p)
		}
		return rows.Err()
	}); err != nil || strings.Join(pkgs, ",") != "7zip.7zip,Mozilla.Firefox" {
		t.Errorf("packages %v %v", pkgs, err)
	}
	// Chocolatey ids may be several; each is one job.
	cj, err := f.svc.InstallApps(f.ctx, sa, win, AppsInput{Manager: "chocolatey", Apps: []string{"githubdesktop"}})
	if err != nil || len(cj) != 2 {
		t.Errorf("githubdesktop: %v %v", cj, err)
	}
	for _, bad := range []AppsInput{
		{Manager: "apt", Apps: []string{"7zip"}}, {Manager: "winget"}, {Manager: "winget", Apps: []string{"nope"}},
	} {
		if _, err := f.svc.InstallApps(f.ctx, sa, win, bad); err == nil {
			t.Errorf("accepted %+v", bad)
		}
	}
	if _, err := f.svc.InstallApps(f.ctx, sa, lnx, AppsInput{Manager: "winget", Apps: []string{"7zip"}}); err == nil {
		t.Error("apps were installed on a Linux computer")
	}
	viewer := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	if _, err := f.svc.InstallApps(f.ctx, viewer, win, AppsInput{Manager: "winget", Apps: []string{"7zip"}}); err == nil {
		t.Error("a viewer installed an application")
	}
}
