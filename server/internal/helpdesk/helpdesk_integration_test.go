//go:build integration

package helpdesk

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"image"
	"image/color"
	"image/jpeg"
	"io"
	"log/slog"
	"net/netip"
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
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

var ip = netip.MustParseAddr("192.0.2.10")

type fixture struct {
	t                   *testing.T
	ctx                 context.Context
	db                  *database.DB
	svc                 *Service
	now                 time.Time
	woken               []uuid.UUID
	acme, other         uuid.UUID
	hq, branch, osite   uuid.UUID
	pc, srv, lnx, opc   uuid.UUID
	admin, tech, viewer access.Caller
	branchTech, outside access.Caller
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB, now: time.Now().UTC().Truncate(time.Second)}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	f.svc = New(inst.DB, audit.New(inst.DB, time.Now), log)
	f.svc.now = func() time.Time { return f.now }
	f.svc.OnWake(func(id uuid.UUID, _ string) { f.woken = append(f.woken, id) })
	f.svc.SetBrand(func(context.Context) (Brand, error) { return Brand{Title: "Contoso IT"}, nil })
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.other = f.id(`INSERT INTO organizations (name) VALUES ('Other') RETURNING id`)
	f.hq = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.acme)
	f.branch = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, f.acme)
	f.osite = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Main') RETURNING id`, f.other)
	f.pc = f.device(f.hq, "PC-01", "windows", "Microsoft Windows 11 Pro")
	f.srv = f.device(f.hq, "SRV-01", "windows", "Microsoft Windows Server 2025")
	f.lnx = f.device(f.hq, "LNX-01", "linux", "Debian GNU/Linux 12")
	f.opc = f.device(f.osite, "OTHER-PC", "windows", "Microsoft Windows 11 Pro")
	f.admin = f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	f.tech = f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	f.viewer = f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	f.branchTech = f.user("branch@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.branch})
	f.outside = f.user("out@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.other})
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

func (f *fixture) device(site uuid.UUID, name, platform, osDesc string) uuid.UUID {
	f.t.Helper()
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, os_description, agent_public_key, enrolled_at,
			agent_last_seen_at, agent_online_until, agent_accepts)
		VALUES ((SELECT organization_id FROM sites WHERE id = $1), $1, $2, $2, $3, $4, $5, now(), now(), now() + interval '1 hour', $6) RETURNING id`,
		site, name, platform, osDesc, key, []string{agentproto.CapHelp})
}

func (f *fixture) user(email string, as ...rbac.Assignment) access.Caller {
	f.t.Helper()
	id := f.id(`INSERT INTO users (email, display_name) VALUES ($1, 'Name of ' || $1) RETURNING id`, email)
	p, err := rbac.NewPrincipal(id, as)
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email})
}

func (f *fixture) enable(org uuid.UUID, by access.Caller) {
	f.t.Helper()
	if _, err := f.svc.SetSettings(f.ctx, by, org, SettingsInput{Enabled: true, ScreenshotDays: 30}); err != nil {
		f.t.Fatal(err)
	}
}

func picture(t *testing.T, w, h int) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	img.Set(1, 1, color.White)
	var b bytes.Buffer
	if err := jpeg.Encode(&b, img, nil); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func (f *fixture) submit(device uuid.UUID, user, text string, shots ...[]byte) (uuid.UUID, error) {
	id := uuid.New()
	_, err := f.svc.Submit(f.ctx, device, ip, agentproto.HelpSubmit{ID: id.String(), User: user, Session: 2, Text: text, Screenshots: shots})
	return id, err
}

func (f *fixture) must(device uuid.UUID, user, text string, shots ...[]byte) uuid.UUID {
	f.t.Helper()
	id, err := f.submit(device, user, text, shots...)
	if err != nil {
		f.t.Fatal(err)
	}
	return id
}

func code(err error) string {
	if e, ok := apperr.As(err); ok {
		return e.Code
	}
	if err != nil {
		return err.Error()
	}
	return ""
}

func TestOffUntilTurnedOnAndWorkstationsOnly(t *testing.T) {
	f := newFixture(t)
	if p := f.svc.Policy(f.ctx, f.pc); p == nil || p.Enabled {
		t.Fatalf("policy before anyone turned it on: %+v", p)
	}
	if _, err := f.submit(f.pc, `ACME\anna`, "help"); code(err) != "help_off" {
		t.Fatalf("submit while off: %v", err)
	}
	for _, c := range []access.Caller{f.tech, f.viewer, f.outside} {
		if _, err := f.svc.SetSettings(f.ctx, c, f.acme, SettingsInput{Enabled: true, ScreenshotDays: 30}); err == nil {
			t.Fatal("someone without org.manage turned Get help on")
		}
	}
	f.enable(f.acme, f.admin)
	on := func(d uuid.UUID) bool { p := f.svc.Policy(f.ctx, d); return p != nil && p.Enabled }
	if !on(f.pc) || on(f.srv) || on(f.lnx) || on(f.opc) {
		t.Fatalf("pc %v srv %v lnx %v other %v", on(f.pc), on(f.srv), on(f.lnx), on(f.opc))
	}
	if _, err := f.svc.SetSettings(f.ctx, f.admin, f.acme, SettingsInput{Enabled: true, IncludeServers: true, ScreenshotDays: 30, Label: "Ask Contoso"}); err != nil {
		t.Fatal(err)
	}
	if !on(f.srv) {
		t.Fatal("servers were included")
	}
	st, err := f.svc.State(f.ctx, f.pc)
	if err != nil || !st.Enabled || st.Label != "Ask Contoso" || st.Organization != "Acme" || st.Title != "Contoso IT" || st.ScreenshotDays != 30 {
		t.Fatalf("state %+v %v", st, err)
	}
	// A site switches it off, or on where the organization has it off.
	if _, err := f.svc.SetSiteSettings(f.ctx, f.admin, f.hq, "off", ""); err != nil {
		t.Fatal(err)
	}
	if on(f.pc) {
		t.Fatal("the site switched it off")
	}
	if got, err := f.svc.SetSiteSettings(f.ctx, f.outside, f.osite, "on", "IT desk"); err != nil || !got.Effective {
		t.Fatalf("site on: %+v %v", got, err)
	}
	if !on(f.opc) {
		t.Fatal("the site switched it on")
	}
	if _, err := f.svc.GetSiteSettings(f.ctx, f.outside, f.hq); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("another organization's site: %v", err)
	}
	got, err := f.svc.GetSettings(f.ctx, f.admin, f.acme)
	// No computer has a linked EasyPatch agent here: the Windows ones are unavailable.
	if err != nil || got.Devices.Unsupported != 1 || got.Devices.Unavailable != 2 || got.Devices.Ready != 0 {
		t.Fatalf("devices %+v %v", got, err)
	}
}

func TestSubmitKeepsOnlyPicturesAndLimitsHold(t *testing.T) {
	f := newFixture(t)
	f.enable(f.acme, f.admin)
	trailing := append(picture(t, 64, 48), []byte("SECRET-TRAILER")...)
	id := f.must(f.pc, "ACME\\anna", "  My printer\x00 is\u202e broken\r\nplease ", trailing)
	var body string
	var data []byte
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		if err := tx.QueryRow(f.ctx, `SELECT body FROM help_requests WHERE id = $1`, id).Scan(&body); err != nil {
			return err
		}
		return tx.QueryRow(f.ctx, `SELECT data FROM help_screenshots WHERE request_id = $1`, id).Scan(&data)
	}); err != nil {
		t.Fatal(err)
	}
	if body != "My printer is broken\nplease" {
		t.Fatalf("body %q", body)
	}
	if bytes.Contains(data, []byte("SECRET-TRAILER")) {
		t.Fatal("bytes after the picture were kept")
	}
	// The same ID again is taken once; from another computer it is refused.
	same := agentproto.HelpSubmit{ID: id.String(), User: "ACME\\anna", Text: "again"}
	if _, err := f.svc.Submit(f.ctx, f.pc, ip, same); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.Submit(f.ctx, f.opc, ip, same); code(err) != "help_id_taken" {
		t.Fatalf("another computer's ID: %v", err)
	}
	if n := f.count(`SELECT count(*) FROM help_requests`); n != 1 {
		t.Fatalf("%d requests", n)
	}
	// One notice, without the person's words; no words in the audit log.
	if n := f.count(`SELECT count(*) FROM notices WHERE kind = 'help_request' AND organization_id = $1 AND resolved_at IS NULL
		AND title || detail NOT LIKE '%printer%'`, f.acme); n != 1 {
		t.Fatalf("%d notices", n)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'help.request.create' AND details::text NOT LIKE '%printer%'`); n != 1 {
		t.Fatalf("%d audit rows", n)
	}
	for name, shots := range map[string][][]byte{
		"not a picture": {[]byte("nope")},
		"too wide":      {picture(t, 2600, 10)},
		"too many":      {picture(t, 8, 8), picture(t, 8, 8), picture(t, 8, 8), picture(t, 8, 8), picture(t, 8, 8)},
		"too big":       {make([]byte, agentproto.MaxHelpShotBytes+1)},
	} {
		if _, err := f.submit(f.pc, "ACME\\bob", "x", shots...); code(err) != "validation_failed" {
			t.Errorf("%s: %v", name, err)
		}
	}
	for _, text := range []string{"", "  ", strings.Repeat("a", 2001)} {
		if _, err := f.submit(f.pc, "ACME\\bob", text); err == nil {
			t.Errorf("text of %d was taken", len(text))
		}
	}
	// Three in ten minutes from a person; five open on a computer.
	f.must(f.pc, "ACME\\anna", "two")
	f.must(f.pc, "acme\\ANNA", "three")
	if _, err := f.submit(f.pc, "ACME\\anna", "four"); code(err) != "help_too_many" {
		t.Fatalf("fourth: %v", err)
	}
	f.must(f.pc, "ACME\\bob", "four")
	f.must(f.pc, "ACME\\bob", "five")
	if _, err := f.submit(f.pc, "ACME\\carl", "six"); code(err) != "help_too_many_open" {
		t.Fatalf("sixth open: %v", err)
	}
}

func TestWhoSeesAndActs(t *testing.T) {
	f := newFixture(t)
	f.enable(f.acme, f.admin)
	id := f.must(f.pc, "ACME\\anna", "My screen flickers", picture(t, 100, 80))
	list := func(c access.Caller) int {
		got, err := f.svc.List(f.ctx, c, Query{})
		if err != nil {
			t.Fatal(err)
		}
		return len(got)
	}
	if list(f.tech) != 1 || list(f.viewer) != 1 || list(f.branchTech) != 0 || list(f.outside) != 0 {
		t.Fatal("the list is not scoped")
	}
	for _, c := range []access.Caller{f.branchTech, f.outside} {
		if _, err := f.svc.Get(f.ctx, c, id); !errors.Is(err, apperr.ErrNotFound) {
			t.Fatalf("get from outside: %v", err)
		}
		if _, err := f.svc.Take(f.ctx, c, id); !errors.Is(err, apperr.ErrNotFound) {
			t.Fatalf("take from outside: %v", err)
		}
	}
	d, err := f.svc.Get(f.ctx, f.viewer, id)
	if err != nil || d.CanManage || d.CanSeeScreen || len(d.Shots) != 0 || d.Screenshots != 1 {
		t.Fatalf("viewer: %+v %v", d, err)
	}
	if _, err := f.svc.Take(f.ctx, f.viewer, id); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("viewer take: %v", err)
	}
	d, err = f.svc.Get(f.ctx, f.tech, id)
	if err != nil || len(d.Shots) != 1 {
		t.Fatalf("tech: %+v %v", d, err)
	}
	if _, err := f.svc.Screenshot(f.ctx, f.viewer, id, d.Shots[0].ID); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("viewer screenshot: %v", err)
	}
	if b, err := f.svc.Screenshot(f.ctx, f.tech, id, d.Shots[0].ID); err != nil || len(b) == 0 {
		t.Fatalf("screenshot: %v", err)
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action = 'help.screenshot.view'`) != 1 {
		t.Fatal("the look was not recorded")
	}

	f.woken = nil
	if d, err = f.svc.Take(f.ctx, f.tech, id); err != nil || d.State != "in_progress" || d.AssigneeName != "Name of tech@example.com" {
		t.Fatalf("take: %+v %v", d, err)
	}
	if len(f.woken) != 1 || f.woken[0] != f.pc {
		t.Fatalf("woken %v", f.woken)
	}
	if d, err = f.svc.Note(f.ctx, f.tech, id, "INTERNAL: cable"); err != nil || d.Events[len(d.Events)-1].Note != "INTERNAL: cable" {
		t.Fatalf("note: %v", err)
	}
	if d, err = f.svc.Close(f.ctx, f.tech, id, "Fixed the cable."); err != nil || d.State != "closed" {
		t.Fatalf("close: %v", err)
	}
	st, err := f.svc.State(f.ctx, f.pc)
	if err != nil || len(st.Requests) != 1 || st.Requests[0].ClosingMessage != "Fixed the cable." || st.Requests[0].State != "closed" {
		t.Fatalf("state %+v %v", st, err)
	}
	if f.count(`SELECT count(*) FROM notices WHERE kind = 'help_request' AND resolved_at IS NULL`) != 0 {
		t.Fatal("the notice stayed open")
	}
	if _, err := f.svc.Take(f.ctx, f.tech, id); code(err) != "help_closed" {
		t.Fatalf("take closed: %v", err)
	}
	if d, err = f.svc.Reopen(f.ctx, f.tech, id); err != nil || d.State != "open" || d.ClosingMessage != "" {
		t.Fatalf("reopen: %v", err)
	}
	if f.count(`SELECT count(*) FROM notices WHERE kind = 'help_request' AND resolved_at IS NULL`) != 1 {
		t.Fatal("a reopened request raises its notice again")
	}
	if d, err = f.svc.DeleteScreenshots(f.ctx, f.tech, id); err != nil || d.Screenshots != 0 {
		t.Fatalf("delete screenshots: %v", err)
	}
	if n, err := f.svc.OpenCount(f.ctx, f.tech); err != nil || n != 1 {
		t.Fatalf("count %d %v", n, err)
	}
	for q, want := range map[*Query]int{
		{Search: "FLICK"}: 1, {Search: "nothing"}: 0, {State: "closed"}: 0, {Mine: true}: 0, {DeviceID: f.pc}: 1, {SiteID: f.branch}: 0,
	} {
		got, err := f.svc.List(f.ctx, f.tech, *q)
		if err != nil || len(got) != want {
			t.Errorf("%+v: %d %v", *q, len(got), err)
		}
	}
	if _, err := f.svc.List(f.ctx, f.tech, Query{State: "bogus"}); err == nil {
		t.Error("a bad state was taken")
	}
}

func TestConnectAsksThePersonFirst(t *testing.T) {
	f := newFixture(t)
	f.enable(f.acme, f.admin)
	id := f.must(f.pc, "ACME\\anna", "help")
	if _, err := f.svc.Ask(f.ctx, f.viewer, id); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("viewer ask: %v", err)
	}
	// Connecting without asking is only for silence.
	if _, err := f.svc.Unasked(f.ctx, f.tech, id); code(err) != "help_no_silence" {
		t.Fatalf("unasked before asking: %v", err)
	}
	d, err := f.svc.Ask(f.ctx, f.tech, id)
	if err != nil || d.Connect == nil || d.Connect.Status != "waiting" {
		t.Fatalf("ask: %+v %v", d, err)
	}
	st, err := f.svc.State(f.ctx, f.pc)
	if err != nil || len(st.Connects) != 1 || st.Connects[0].Technician != "Name of tech@example.com" || st.Connects[0].User != "ACME\\anna" || st.Connects[0].Session != 2 {
		t.Fatalf("state %+v %v", st, err)
	}
	ask := st.Connects[0].ID
	// Another computer, or another user, cannot answer.
	for _, x := range []struct {
		device uuid.UUID
		user   string
	}{{f.opc, "ACME\\anna"}, {f.pc, "ACME\\bob"}} {
		err := f.svc.Answer(f.ctx, x.device, ip, agentproto.HelpConnectAnswer{ID: ask, Answer: "allow", User: x.user})
		if code(err) != "help_ask_over" {
			t.Fatalf("answer from %v: %v", x, err)
		}
	}
	if err := f.svc.Answer(f.ctx, f.pc, ip, agentproto.HelpConnectAnswer{ID: ask, Answer: "maybe", User: "ACME\\anna"}); err == nil {
		t.Fatal("a bad answer was taken")
	}
	if err := f.svc.Answer(f.ctx, f.pc, ip, agentproto.HelpConnectAnswer{ID: ask, Answer: "refuse", User: "ACME\\anna"}); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.Answer(f.ctx, f.pc, ip, agentproto.HelpConnectAnswer{ID: ask, Answer: "allow", User: "ACME\\anna"}); code(err) != "help_ask_over" {
		t.Fatalf("second answer: %v", err)
	}
	if _, err := f.svc.Unasked(f.ctx, f.tech, id); code(err) != "help_no_silence" {
		t.Fatalf("unasked after Not now: %v", err)
	}
	// No answer in two minutes.
	f.now = f.now.Add(time.Second)
	if _, err := f.svc.Ask(f.ctx, f.tech, id); err != nil {
		t.Fatal(err)
	}
	st, _ = f.svc.State(f.ctx, f.pc)
	late := st.Connects[0].ID
	f.now = f.now.Add(ConnectWithin + time.Second)
	if err := f.svc.Answer(f.ctx, f.pc, ip, agentproto.HelpConnectAnswer{ID: late, Answer: "allow", User: "ACME\\anna"}); code(err) != "help_ask_over" {
		t.Fatalf("late answer: %v", err)
	}
	if d, _ = f.svc.Get(f.ctx, f.tech, id); d.Connect.Status != "timeout" {
		t.Fatalf("status %s", d.Connect.Status)
	}
	if err := f.svc.Tidy(f.ctx); err != nil {
		t.Fatal(err)
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action = 'help.connect.timeout'`) != 1 {
		t.Fatal("the silence was not recorded")
	}
	if _, err := f.svc.Unasked(f.ctx, f.tech, id); err != nil {
		t.Fatal(err)
	}
	for _, a := range []string{ActionConnectAsk, ActionConnectRefuse, ActionConnectUnasked} {
		if f.count(`SELECT count(*) FROM audit_log WHERE action = $1`, a) == 0 {
			t.Errorf("no %s record", a)
		}
	}
	// Offline and too-old agents cannot be asked.
	f.exec(`UPDATE devices SET agent_accepts = '{}' WHERE id = $1`, f.pc)
	if _, err := f.svc.Ask(f.ctx, f.tech, id); code(err) != "help_agent_old" {
		t.Fatalf("old agent: %v", err)
	}
	f.exec(`UPDATE devices SET agent_online_until = now() - interval '1 day' WHERE id = $1`, f.pc)
	f.now = time.Now()
	if _, err := f.svc.Ask(f.ctx, f.tech, id); code(err) != "help_device_offline" {
		t.Fatalf("offline: %v", err)
	}
}

func TestTidyExpiresAndRemoves(t *testing.T) {
	f := newFixture(t)
	f.enable(f.acme, f.admin)
	id := f.must(f.pc, "ACME\\anna", "help", picture(t, 20, 20))
	gone := f.must(f.pc, "ACME\\bob", "old")
	if _, err := f.svc.Close(f.ctx, f.tech, gone, ""); err != nil {
		t.Fatal(err)
	}
	// Outside the development scope nothing is removed.
	restore := devscope.Set(f.other)
	f.now = f.now.Add(ClosedKept + 48*time.Hour)
	if err := f.svc.Tidy(f.ctx); err != nil {
		t.Fatal(err)
	}
	restore()
	if f.count(`SELECT count(*) FROM help_screenshots`) != 1 {
		t.Fatal("removed outside the scope")
	}
	if err := f.svc.Tidy(f.ctx); err != nil {
		t.Fatal(err)
	}
	if f.count(`SELECT count(*) FROM help_screenshots`) != 0 || f.count(`SELECT count(*) FROM help_requests WHERE id = $1`, gone) != 0 ||
		f.count(`SELECT count(*) FROM help_requests WHERE id = $1`, id) != 1 {
		t.Fatal("tidy kept or removed the wrong things")
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action = 'help.screenshot.expire'`) != 1 {
		t.Fatal("the expiry was not recorded")
	}
	// A deleted computer takes its requests with it, and their notices resolve.
	f.exec(`DELETE FROM devices WHERE id = $1`, f.pc)
	if err := f.svc.Tidy(f.ctx); err != nil {
		t.Fatal(err)
	}
	if f.count(`SELECT count(*) FROM help_requests`) != 0 || f.count(`SELECT count(*) FROM notices WHERE resolved_at IS NULL AND kind = 'help_request'`) != 0 {
		t.Fatal("left behind")
	}
}

func TestRowLevelSecurity(t *testing.T) {
	f := newFixture(t)
	f.enable(f.acme, f.admin)
	f.must(f.pc, "ACME\\anna", "help", picture(t, 20, 20))
	for _, c := range []struct {
		who  access.Caller
		want int
	}{{f.tech, 1}, {f.outside, 0}, {f.branchTech, 0}} {
		for _, table := range []string{"help_requests", "help_screenshots", "help_events"} {
			var n int
			if err := f.db.ReadTx(f.ctx, c.who.Scope, func(tx pgx.Tx) error {
				return tx.QueryRow(f.ctx, `SELECT count(*) FROM `+table).Scan(&n)
			}); err != nil {
				t.Fatal(err)
			}
			if n != c.want {
				t.Errorf("%s as %s: %d rows", table, c.who.Actor.Label, n)
			}
		}
	}
	// A reader's scope cannot write.
	err := f.db.InTx(f.ctx, f.tech.Scope, func(tx pgx.Tx) error {
		tag, err := tx.Exec(f.ctx, `UPDATE help_requests SET body = 'changed'`)
		if err == nil && tag.RowsAffected() != 0 {
			return errors.New("a row was changed")
		}
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
}
