//go:build integration

package trmmimport

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"net/netip"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type fx struct {
	t      *testing.T
	ctx    context.Context
	inst   *testdb.Instance
	db     *database.DB
	svc    *Service
	agents *agents.Service
	trmm   *fakeTRMM
	logs   *syncBuffer
	// super is a super administrator; admin an organization administrator.
	super, admin access.Caller
	// contoso and mainOffice exist before the import, named in another case.
	contoso, mainOffice uuid.UUID
	// srv is a device of mainOffice that is TRMM's SRV-01.
	srv uuid.UUID
}

type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

func newFx(t *testing.T) *fx {
	t.Helper()
	inst := testdb.New(t)
	f := &fx{t: t, ctx: context.Background(), inst: inst, db: inst.DB, logs: &syncBuffer{}}
	log := slog.New(slog.NewTextHandler(f.logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	au := audit.New(inst.DB, time.Now)
	f.agents = agents.New(inst.DB, au, nil, log)
	f.trmm = newFakeTRMM(t)
	f.trmm.contoso()
	// WS-12 of Head Office answers with a long output.
	a := listAgent(12, "WS-12", "Head Office", "Fabrikam", "windows", "amd64", win11, "online", "SN-WS-0012", "workstation")
	f.trmm.agents[21] = append(f.trmm.agents[21], a)
	f.trmm.details[agentID(12)] = detailOf(a, 21, "Europe/London", manualPolicy)
	svc, err := New(Deps{DB: inst.DB, Audit: au, Tokens: f.agents, Log: log, Dial: f.trmm.dial, RootCAs: f.trmm.roots()})
	if err != nil {
		t.Fatal(err)
	}
	svc.SetAddresses(func() []Address { return []Address{{URL: "https://rmm.example.net"}, {URL: "https://10.1.2.3:8443"}} })
	svc.heartbeat = 50 * time.Millisecond
	f.svc = svc
	f.contoso = f.id(`INSERT INTO organizations (name, timezone) VALUES ('CONTOSO', 'America/Chicago') RETURNING id`)
	f.mainOffice = f.id(`INSERT INTO sites (organization_id, name, timezone) VALUES ($1, 'main office', 'America/Chicago') RETURNING id`, f.contoso)
	f.srv = f.device(f.mainOffice, "srv-01.corp.example.com", "sn-srv-0002", "windows")
	f.super = f.user("root@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	f.admin = f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.contoso})
	return f
}

func (f *fx) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) }); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fx) exec(sql string, args ...any) {
	f.t.Helper()
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(f.ctx, sql, args...); return err }); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fx) count(sql string, args ...any) int {
	f.t.Helper()
	var n int
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&n) }); err != nil {
		f.t.Fatal(err)
	}
	return n
}

func (f *fx) text(sql string, args ...any) string {
	f.t.Helper()
	var s string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&s) }); err != nil {
		f.t.Fatal(err)
	}
	return s
}

func (f *fx) user(email string, as ...rbac.Assignment) access.Caller {
	f.t.Helper()
	id := f.id(`INSERT INTO users (email, display_name) VALUES ($1, 'Name of ' || $1) RETURNING id`, email)
	p, err := rbac.NewPrincipal(id, as)
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email})
}

// device makes an enrolled device with a serial in its inventory.
func (f *fx) device(site uuid.UUID, host, serial, platform string) uuid.UUID {
	f.t.Helper()
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	id := f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ((SELECT organization_id FROM sites WHERE id = $1), $1, $2, $2, $3, $4, now(), now()) RETURNING id`, site, host, platform, key)
	f.inventory(id, serial)
	return id
}

func (f *fx) inventory(device uuid.UUID, serial string) {
	f.t.Helper()
	b, _ := json.Marshal(map[string]any{"system": map[string]any{"serial": serial}})
	f.exec(`INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('a', 64), $2)
		ON CONFLICT (device_id) DO UPDATE SET data = EXCLUDED.data`, device, b)
}

// begin connects and chooses the three sites.
func (f *fx) begin() uuid.UUID {
	f.t.Helper()
	con, err := f.svc.Connect(f.ctx, f.super, ConnectInput{Address: fakeAddress}, fakeKey)
	if err != nil {
		f.t.Fatal(err)
	}
	if _, err := f.svc.ChooseSites(f.ctx, f.super, con.Import.ID, SiteChoice{SiteIDs: []int64{21, 11, 12, 11}}, fakeKey); err != nil {
		f.t.Fatal(err)
	}
	return con.Import.ID
}

func (f *fx) imported() uuid.UUID {
	f.t.Helper()
	id := f.begin()
	if _, err := f.svc.Import(f.ctx, f.super, id, PlanInput{}, fakeKey); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fx) computer(host string) uuid.UUID {
	f.t.Helper()
	return f.id(`SELECT id FROM trmm_expected_computers WHERE hostname = $1`, host)
}

// dump is every row of every table as text, read as the superuser.
func (f *fx) dump() string {
	f.t.Helper()
	conn, err := pgx.Connect(f.ctx, f.inst.SuperDSN)
	if err != nil {
		f.t.Fatal(err)
	}
	defer func() { _ = conn.Close(f.ctx) }()
	rows, err := conn.Query(f.ctx, `SELECT quote_ident(table_name) FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE'`)
	if err != nil {
		f.t.Fatal(err)
	}
	var tables []string
	for rows.Next() {
		var n string
		if err := rows.Scan(&n); err != nil {
			f.t.Fatal(err)
		}
		tables = append(tables, n)
	}
	rows.Close()
	var b strings.Builder
	for _, tbl := range tables {
		var s string
		if err := conn.QueryRow(f.ctx, `SELECT coalesce(string_agg(t::text, E'\n'), '') FROM `+tbl+` t`).Scan(&s); err != nil {
			f.t.Fatalf("%s: %v", tbl, err)
		}
		b.WriteString(tbl + "\n" + s + "\n")
	}
	return b.String()
}

func kindOf(err error) apperr.Kind {
	if ae, ok := apperr.As(err); ok {
		return ae.Kind
	}
	return 0
}

func planSite(p *Plan, trmmSite int64) *PlanSite {
	for i := range p.Organizations {
		for j := range p.Organizations[i].Sites {
			if p.Organizations[i].Sites[j].TRMMSiteID == trmmSite {
				return &p.Organizations[i].Sites[j]
			}
		}
	}
	return nil
}

func planComputer(p *Plan, host string) *PlanComputer {
	for _, o := range p.Organizations {
		for _, s := range o.Sites {
			for i := range s.Computers {
				if s.Computers[i].Hostname == host {
					return &s.Computers[i]
				}
			}
		}
	}
	return nil
}

func TestPreviewIsRolledBackAndImportMakesIt(t *testing.T) {
	f := newFx(t)
	con, err := f.svc.Connect(f.ctx, f.super, ConnectInput{Address: " https://EXAMPLE.com/ "}, fakeKey)
	if err != nil {
		t.Fatal(err)
	}
	v := con.Visible
	if con.Import.Address != fakeAddress || con.Import.Version != "1.6.1" || v.ClientCount != 2 || v.SiteCount != 3 ||
		!strings.HasPrefix(v.Notice, "This key can see 2 clients and 3 sites. If that is more than you allowed, stop and fix the role in TRMM") {
		t.Fatalf("connect %+v %+v", con.Import, v)
	}
	if v.Clients[0].Name != "Contoso" || len(v.Clients[0].Sites) != 2 || v.Clients[0].Sites[0].Computers != 6 {
		t.Errorf("visible %+v", v.Clients)
	}
	id := con.Import.ID
	if _, err := f.svc.Preview(f.ctx, f.super, id, PlanInput{}, fakeKey); kindOf(err) != apperr.KindConflict {
		t.Errorf("a preview before sites were chosen: %v", err)
	}
	if _, err := f.svc.ChooseSites(f.ctx, f.super, id, SiteChoice{SiteIDs: []int64{11, 99}}, fakeKey); kindOf(err) != apperr.KindInvalid {
		t.Errorf("a site the key does not see: %v", err)
	}
	imp, err := f.svc.ChooseSites(f.ctx, f.super, id, SiteChoice{SiteIDs: []int64{21, 11, 12}}, fakeKey)
	if err != nil || len(imp.Sites) != 3 || imp.Sites[0].Name != "Main Office" || imp.Sites[2].ClientName != "Fabrikam" {
		t.Fatalf("sites %+v %v", imp, err)
	}
	vis, err := f.svc.Visible(f.ctx, f.super, id, fakeKey)
	if err != nil || !vis.Clients[0].Sites[0].Chosen {
		t.Errorf("visible again %+v %v", vis, err)
	}

	before := map[string]int{}
	tables := []string{"organizations", "sites", "devices", "device_months", "trmm_links", "trmm_expected_computers", "enrollment_tokens"}
	for _, tbl := range tables {
		before[tbl] = f.count(`SELECT count(*) FROM ` + tbl)
	}
	if _, err := f.svc.Preview(f.ctx, f.super, id, PlanInput{Timezones: map[string]string{"12": "Mars/Olympus"}}, fakeKey); kindOf(err) != apperr.KindInvalid {
		t.Errorf("a time zone that is none: %v", err)
	}
	plan, err := f.svc.Preview(f.ctx, f.super, id, PlanInput{}, fakeKey)
	if err != nil {
		t.Fatal(err)
	}
	for _, tbl := range tables {
		if n := f.count(`SELECT count(*) FROM ` + tbl); n != before[tbl] {
			t.Errorf("the preview left %d rows in %s, %d before", n, tbl, before[tbl])
		}
	}
	if plan.Applied || len(plan.Organizations) != 2 {
		t.Fatalf("plan %+v", plan)
	}
	c := plan.Organizations[0]
	if c.Action != ActionJoin || c.OrganizationID == nil || *c.OrganizationID != f.contoso || c.Name != "CONTOSO" {
		t.Errorf("Contoso joins CONTOSO: %+v", c)
	}
	if fab := plan.Organizations[1]; fab.Action != ActionCreate || fab.OrganizationID != nil || fab.Name != "Fabrikam" {
		t.Errorf("Fabrikam is made: %+v", fab)
	}
	main, ware, head := planSite(plan, 11), planSite(plan, 12), planSite(plan, 21)
	if main.Action != ActionJoin || main.SiteID == nil || *main.SiteID != f.mainOffice || main.Timezone != "America/Chicago" || main.TimezoneFrom != "site" {
		t.Errorf("Main Office joins: %+v", main)
	}
	if ware.Action != ActionCreate || ware.SiteID != nil || ware.Timezone != "America/New_York" || ware.TimezoneFrom != "computers" {
		t.Errorf("Warehouse: %+v", ware)
	}
	if head.Action != ActionCreate || head.Timezone != "Europe/London" {
		t.Errorf("Head Office: %+v", head)
	}
	for host, want := range map[string][2]string{
		"WS-01": {"can_move", ""}, "SRV-01": {"already", ""}, "OLD-01": {"stays", ReasonOlderWindows}, "MAC-01": {"stays", ReasonMacOS},
		"LNX-01": {"can_move", ""}, "WS-06": {"offline", ReasonOffline}, "WS-07": {"stays", ReasonWindows32}, "WS-08": {"needs_look", ReasonJunkSerial},
		"WS-09": {"can_move", ""}, "WS-12": {"can_move", ""},
	} {
		pc := planComputer(plan, host)
		if pc == nil || string(pc.Sort) != want[0] || pc.Reason != want[1] || pc.Change != ChangeNew || pc.ExpectedComputerID != nil {
			t.Errorf("%s: %+v", host, pc)
		}
	}
	if pc := planComputer(plan, "SRV-01"); pc.DeviceID == nil || *pc.DeviceID != f.srv {
		t.Errorf("SRV-01 is the device: %+v", pc)
	}
	if main.Counts.CanMove != 2 || main.Counts.Already != 1 || main.Counts.Stays != 2 || main.Counts.Offline != 1 || ware.Counts.NeedsLook != 1 {
		t.Errorf("counts %+v %+v", main.Counts, ware.Counts)
	}
	if plan.Counts.OrganizationsCreated != 1 || plan.Counts.OrganizationsJoined != 1 || plan.Counts.SitesCreated != 2 || plan.Counts.SitesJoined != 1 ||
		plan.Counts.Computers != 10 || plan.Counts.ComputersNew != 10 {
		t.Errorf("plan counts %+v", plan.Counts)
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action = 'trmm.preview'`) != 1 || f.count(`SELECT count(*) FROM audit_log WHERE action = 'organization.create'`) != 0 {
		t.Error("the preview's audit")
	}

	// Import: the same plan, written.
	changed := 0
	f.svc.OnChange(func() { changed++ })
	done, err := f.svc.Import(f.ctx, f.super, id, PlanInput{Timezones: map[string]string{"21": "Europe/Paris"}}, fakeKey)
	if err != nil {
		t.Fatal(err)
	}
	if !done.Applied || changed != 1 || planSite(done, 21).Timezone != "Europe/Paris" || planSite(done, 21).TimezoneFrom != "chosen" {
		t.Errorf("import %+v %d", done, changed)
	}
	fab := *done.Organizations[1].OrganizationID
	if f.text(`SELECT timezone FROM organizations WHERE id = $1`, fab) != "Europe/Paris" ||
		f.text(`SELECT timezone FROM sites WHERE name = 'Warehouse'`) != "America/New_York" {
		t.Error("time zones")
	}
	if f.count(`SELECT count(*) FROM organizations`) != before["organizations"]+1 || f.count(`SELECT count(*) FROM sites`) != before["sites"]+2 {
		t.Error("organizations and sites made")
	}
	if f.count(`SELECT count(*) FROM trmm_expected_computers`) != 10 || f.count(`SELECT count(*) FROM trmm_links WHERE kind = 'client'`) != 2 ||
		f.count(`SELECT count(*) FROM trmm_links WHERE kind = 'site'`) != 3 || f.count(`SELECT count(*) FROM trmm_links WHERE kind = 'agent'`) != 10 {
		t.Error("expected computers and links")
	}
	// Expected computers are not devices: no device, no month counted.
	if f.count(`SELECT count(*) FROM devices`) != before["devices"] || f.count(`SELECT count(*) FROM device_months`) != before["device_months"] {
		t.Error("the import made devices or counted months")
	}
	if f.text(`SELECT state || ' ' || matched_by FROM trmm_expected_computers WHERE device_id = $1`, f.srv) != "moved already" ||
		f.text(`SELECT role FROM devices WHERE id = $1`, f.srv) != "server" {
		t.Error("SRV-01 is linked and its role set")
	}
	if f.text(`SELECT state FROM trmm_expected_computers WHERE hostname = 'MAC-01'`) != "cannot_move" ||
		f.text(`SELECT state FROM trmm_expected_computers WHERE hostname = 'WS-01'`) != "waiting" {
		t.Error("states")
	}
	for action, n := range map[string]int{"trmm.connect": 1, "trmm.preview": 1, "trmm.import": 1, "organization.create": 1, "site.create": 2} {
		if got := f.count(`SELECT count(*) FROM audit_log WHERE action = $1`, action); got != n {
			t.Errorf("%d %s records", got, action)
		}
	}
	if f.text(`SELECT details->>'organizationsJoined' FROM audit_log WHERE action = 'trmm.import'`) != "1" {
		t.Error("the import's audit has its counts")
	}
	if strings.Contains(f.dump(), fakeKey) || strings.Contains(f.logs.String(), fakeKey) {
		t.Error("the key was stored or logged")
	}
}

func TestImportAgainMatchesByTRMMID(t *testing.T) {
	f := newFx(t)
	id := f.imported()
	fab := f.id(`SELECT easyrmm_id FROM trmm_links WHERE kind = 'client' AND trmm_id = '2'`)
	orgs, sites := f.count(`SELECT count(*) FROM organizations`), f.count(`SELECT count(*) FROM sites`)
	// Renamed in EasyRMM and in TRMM; one computer gone from TRMM.
	f.exec(`UPDATE organizations SET name = 'Fabrikam Ltd' WHERE id = $1`, fab)
	f.trmm.mu.Lock()
	f.trmm.clients[1]["name"] = "Fabrikam Inc"
	for _, s := range f.trmm.sites {
		if s["id"] == int64(21) {
			s["client_name"] = "Fabrikam Inc"
		}
	}
	f.trmm.agents[11] = f.trmm.agents[11][:5] // WS-06 is gone
	f.trmm.mu.Unlock()
	plan, err := f.svc.Import(f.ctx, f.super, id, PlanInput{}, fakeKey)
	if err != nil {
		t.Fatal(err)
	}
	if f.count(`SELECT count(*) FROM organizations`) != orgs || f.count(`SELECT count(*) FROM sites`) != sites {
		t.Error("a second import made organizations or sites")
	}
	if o := plan.Organizations[1]; o.Action != ActionLinked || o.Name != "Fabrikam Ltd" || f.text(`SELECT name FROM organizations WHERE id = $1`, fab) != "Fabrikam Ltd" {
		t.Errorf("the EasyRMM name is kept: %+v", o)
	}
	if plan.Organizations[0].Action != ActionLinked || planSite(plan, 12).Action != ActionLinked {
		t.Error("linked by ID")
	}
	main := planSite(plan, 11)
	if len(main.Gone) != 1 || main.Gone[0].Hostname != "WS-06" || plan.Counts.Gone != 1 || plan.Counts.ComputersNew != 0 {
		t.Errorf("gone %+v counts %+v", main.Gone, plan.Counts)
	}
	if f.count(`SELECT count(*) FROM trmm_expected_computers WHERE hostname = 'WS-06' AND gone_at IS NOT NULL`) != 1 ||
		f.count(`SELECT count(*) FROM trmm_links WHERE kind = 'agent' AND gone_at IS NOT NULL`) != 1 {
		t.Error("nothing is deleted when gone from TRMM; it is marked")
	}
	for _, pc := range main.Computers {
		if pc.Change != ChangeUnchanged {
			t.Errorf("%s changed: %s", pc.Hostname, pc.Change)
		}
	}
	// Again: the same, nothing new.
	again, err := f.svc.Import(f.ctx, f.super, id, PlanInput{}, fakeKey)
	if err != nil || again.Counts.ComputersNew != 0 || again.Counts.ComputersUpdated != 0 || again.Counts.Gone != 1 {
		t.Errorf("again %+v %v", again.Counts, err)
	}
	// Back in TRMM: no longer gone.
	f.trmm.contoso()
	f.trmm.mu.Lock()
	// A host name in two sites, a shared serial and a name with "|".
	add := func(n int, host, serial string) {
		a := listAgent(n, host, "Head Office", "Fabrikam", "windows", "amd64", win11, "online", serial, "workstation")
		f.trmm.agents[21] = append(f.trmm.agents[21], a)
		f.trmm.details[agentID(n)] = detailOf(a, 21, "Europe/London", manualPolicy)
	}
	add(20, "ws-01", "SN-OTHER-0020")
	add(21, "WS-21", "SN-WS-0009")
	add(22, "WS|22", "SN-WS-0022")
	f.trmm.mu.Unlock()
	p, err := f.svc.Preview(f.ctx, f.super, id, PlanInput{}, fakeKey)
	if err != nil {
		t.Fatal(err)
	}
	if len(planSite(p, 11).Gone) != 0 || planComputer(p, "WS-06").Change != ChangeUpdated {
		t.Error("WS-06 is back")
	}
	for host, reason := range map[string]string{"WS-01": ReasonHostTwoSites, "ws-01": ReasonHostTwoSites, "WS-09": ReasonDuplicateSerial,
		"WS-21": ReasonDuplicateSerial, "WS|22": ReasonPipeInName} {
		if pc := planComputer(p, host); pc == nil || pc.Sort != SortNeedsLook || pc.Reason != reason {
			t.Errorf("%s: %+v", host, pc)
		}
	}
}

func TestOnlySuperAdministratorsAndRowSecurity(t *testing.T) {
	f := newFx(t)
	id := f.imported()
	for name, err := range map[string]error{
		"connect": func() error {
			_, err := f.svc.Connect(f.ctx, f.admin, ConnectInput{Address: fakeAddress}, fakeKey)
			return err
		}(),
		"list":    func() error { _, err := f.svc.ListImports(f.ctx, f.admin); return err }(),
		"get":     func() error { _, err := f.svc.GetProgress(f.ctx, f.admin, id); return err }(),
		"preview": func() error { _, err := f.svc.Preview(f.ctx, f.admin, id, PlanInput{}, fakeKey); return err }(),
		"move": func() error {
			_, err := f.svc.StartMove(f.ctx, f.admin, id, MoveInput{ComputerIDs: []uuid.UUID{f.computer("WS-01")}}, fakeKey)
			return err
		}(),
		"link": func() error { _, err := f.svc.ConfirmLink(f.ctx, f.admin, id, f.computer("WS-01"), f.srv); return err }(),
	} {
		if !errors.Is(err, apperr.ErrForbidden) {
			t.Errorf("%s by an organization administrator: %v", name, err)
		}
	}
	fab := f.id(`SELECT easyrmm_id FROM trmm_links WHERE kind = 'client' AND trmm_id = '2'`)
	ware := f.id(`SELECT easyrmm_id FROM trmm_links WHERE kind = 'site' AND trmm_id = '12'`)
	read := func(scope database.Scope, sql string) int {
		var n int
		if err := f.db.ReadTx(f.ctx, scope, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql).Scan(&n) }); err != nil {
			t.Fatal(err)
		}
		return n
	}
	orgScope := database.Scope{Orgs: []uuid.UUID{fab}}
	siteScope := database.Scope{Sites: []uuid.UUID{ware}, ReadOrgs: []uuid.UUID{f.contoso}}
	for sql, want := range map[string][2]int{
		`SELECT count(*) FROM trmm_imports`:            {0, 0},
		`SELECT count(*) FROM trmm_expected_computers`: {2, 2},
		`SELECT count(*) FROM trmm_links`:              {4, 3},
		`SELECT count(*) FROM trmm_moves`:              {0, 0},
	} {
		if got := read(orgScope, sql); got != want[0] {
			t.Errorf("Fabrikam's scope: %s = %d", sql, got)
		}
		if got := read(siteScope, sql); got != want[1] {
			t.Errorf("Warehouse's scope: %s = %d", sql, got)
		}
	}
	// Writes are the platform's: an organization's scope changes nothing.
	var n int64
	if err := f.db.InTx(f.ctx, orgScope, func(tx pgx.Tx) error {
		tag, err := tx.Exec(f.ctx, `UPDATE trmm_expected_computers SET hostname = 'X'`)
		n = tag.RowsAffected()
		return err
	}); err != nil || n != 0 {
		t.Errorf("an organization's scope wrote %d rows: %v", n, err)
	}
}

// enrollAnswer is a computer running the installer: it enrolls with the
// token in the body, and answers as the agent does.
func (f *fx) enrollAnswer(host, platform string, sayDevice bool, devices *sync.Map) func(string, scriptRequest) (int, any) {
	tokenRe := regexp.MustCompile(`EASYRMM_TOKEN\s*=\s*'(ert_[A-Za-z0-9_-]+)'`)
	return func(_ string, body scriptRequest) (int, any) {
		m := tokenRe.FindStringSubmatch(body.Code)
		if m == nil {
			return http.StatusOK, map[string]any{"stdout": "", "stderr": "no token", "retcode": 1}
		}
		pub, _, _ := ed25519.GenerateKey(rand.Reader)
		resp, err := f.agents.Enroll(f.ctx, netip.MustParseAddr("192.0.2.50"), agentproto.EnrollRequest{Token: m[1],
			PublicKey: base64.StdEncoding.EncodeToString(pub), Facts: agentproto.Facts{Hostname: host, OS: "x", Platform: platform, Arch: "amd64", AgentVersion: "1.0.0"}})
		if err != nil {
			return http.StatusOK, map[string]any{"stdout": "", "stderr": err.Error(), "retcode": 1}
		}
		devices.Store(host, resp.DeviceID)
		out := "easyrmm: downloading the agent\n"
		if sayDevice {
			out += "Enrolled with https://rmm.example.net as device " + resp.DeviceID + ".\n"
		}
		return http.StatusOK, map[string]any{"stdout": out + "easyrmm: done.\n", "stderr": "", "retcode": 0, "execution_time": "30.1"}
	}
}

func (f *fx) waitRun(imp, run uuid.UUID) *Run {
	f.t.Helper()
	deadline := time.Now().Add(30 * time.Second)
	for time.Now().Before(deadline) {
		r, err := f.svc.GetRun(f.ctx, f.super, imp, run)
		if err != nil {
			f.t.Fatal(err)
		}
		if r.State == "ended" && f.svc.liveRun(run) == nil {
			return r
		}
		time.Sleep(20 * time.Millisecond)
	}
	f.t.Fatal("the run did not end")
	return nil
}

func moveOf(r *Run, host string) *Move {
	for i := range r.Moves {
		if r.Moves[i].Hostname == host {
			return &r.Moves[i]
		}
	}
	return nil
}

func TestMoveRun(t *testing.T) {
	f := newFx(t)
	id := f.imported()
	var devices sync.Map
	ws01, lnx := f.enrollAnswer("WS-01", "windows", true, &devices), f.enrollAnswer("lnx-01", "linux", false, &devices)
	long := "easyrmm: " + strings.Repeat("progress line\n", 600) + "the key was " + fakeKey + "\neasyrmm: the agent was not installed (exit code 5)\n"
	f.trmm.answer = func(agent string, body scriptRequest) (int, any) {
		switch agent {
		case agentID(1):
			return ws01(agent, body)
		case agentID(5):
			return lnx(agent, body)
		}
		return http.StatusOK, map[string]any{"stdout": long, "stderr": "", "retcode": 1}
	}
	f.trmm.setDetail(9, "site", 99) // WS-09 moved to a site outside the import

	chosen := []uuid.UUID{f.computer("WS-01"), f.computer("LNX-01"), f.computer("WS-06"), f.computer("WS-09"), f.computer("WS-12")}
	for host, err := range map[string]error{
		"OLD-01": func() error {
			_, err := f.svc.MoveConfirmation(f.ctx, f.super, id, []uuid.UUID{f.computer("OLD-01")})
			return err
		}(),
		"SRV-01": func() error {
			_, err := f.svc.MoveConfirmation(f.ctx, f.super, id, []uuid.UUID{f.computer("SRV-01")})
			return err
		}(),
		"WS-08": func() error {
			_, err := f.svc.MoveConfirmation(f.ctx, f.super, id, []uuid.UUID{f.computer("WS-08")})
			return err
		}(),
		"none": func() error { _, err := f.svc.MoveConfirmation(f.ctx, f.super, id, nil); return err }(),
		"other": func() error {
			_, err := f.svc.MoveConfirmation(f.ctx, f.super, id, []uuid.UUID{uuid.New()})
			return err
		}(),
	} {
		if kindOf(err) != apperr.KindInvalid {
			t.Errorf("%s cannot be moved: %v", host, err)
		}
	}
	conf, err := f.svc.MoveConfirmation(f.ctx, f.super, id, chosen)
	if err != nil {
		t.Fatal(err)
	}
	if conf.Sentence != "Install EasyRMM's agent on 5 computers in Head Office and main office through TacticalRMM. Their TRMM agent stays." {
		t.Errorf("sentence %q", conf.Sentence)
	}
	if _, err := f.svc.StartMove(f.ctx, f.super, id, MoveInput{ComputerIDs: chosen, Confirm: "yes"}, fakeKey); kindOf(err) != apperr.KindInvalid {
		t.Errorf("a wrong sentence: %v", err)
	}
	if _, err := f.svc.StartMove(f.ctx, f.super, id, MoveInput{ComputerIDs: chosen, Confirm: conf.Sentence}, ""); kindOf(err) != apperr.KindInvalid {
		t.Errorf("no key: %v", err)
	}
	if _, err := f.svc.StartMove(f.ctx, f.super, id, MoveInput{ComputerIDs: chosen, Confirm: conf.Sentence, Address: "https://elsewhere.example"}, fakeKey); kindOf(err) != apperr.KindInvalid {
		t.Errorf("an address not the server's: %v", err)
	}
	if f.count(`SELECT count(*) FROM enrollment_tokens`) != 0 {
		t.Fatal("a refused run made tokens")
	}
	started := time.Now()
	run, err := f.svc.StartMove(f.ctx, f.super, id, MoveInput{ComputerIDs: chosen, Confirm: conf.Sentence}, fakeKey)
	if err != nil {
		t.Fatal(err)
	}
	if len(run.Moves) != 5 {
		t.Fatalf("run %+v", run)
	}
	end := f.waitRun(id, run.ID)
	if end.KeyHeld || end.EndReason != "finished" || end.NeedsKey {
		t.Errorf("end %+v", end)
	}

	// Tokens: one per site, as many uses as computers chosen there, a day, not kept, revoked at the end.
	rows := f.count(`SELECT count(*) FROM enrollment_tokens`)
	if rows != 2 {
		t.Fatalf("%d tokens", rows)
	}
	if f.count(`SELECT count(*) FROM enrollment_tokens WHERE site_id = $1 AND max_uses = 3 AND uses = 2`, f.mainOffice) != 1 ||
		f.count(`SELECT count(*) FROM enrollment_tokens WHERE max_uses = 2 AND uses = 0`) != 1 {
		t.Error("max uses per site")
	}
	if f.count(`SELECT count(*) FROM enrollment_tokens WHERE revoked_at IS NOT NULL AND token_sealed IS NULL
			AND expires_at BETWEEN $1::timestamptz + interval '23 hours 59 minutes' AND $1::timestamptz + interval '24 hours 1 minute'`, started) != 2 {
		t.Error("the tokens expire in a day, are not kept and are revoked")
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action = 'enrollment_token.create' AND details->>'purpose' = 'trmm_import'`) != 2 {
		t.Error("the tokens' audit")
	}

	// The calls: a pre-read before each install, none for the computers refused.
	calls := f.trmm.callList()
	idx := func(c string) int {
		for i, x := range calls {
			if x == c {
				return i
			}
		}
		return -1
	}
	for _, n := range []int{1, 5, 12} {
		get, post := idx("GET /agents/"+agentID(n)+"/"), idx("POST /scripts/"+agentID(n)+"/test/")
		if get < 0 || post < 0 || get > post {
			t.Errorf("agent %d: pre-read at %d, install at %d", n, get, post)
		}
	}
	for _, n := range []int{6, 9} {
		if idx("GET /agents/"+agentID(n)+"/") < 0 || idx("POST /scripts/"+agentID(n)+"/test/") >= 0 {
			t.Errorf("agent %d was installed on", n)
		}
	}
	scripts := f.trmm.scriptCalls()
	if len(scripts) != 3 {
		t.Fatalf("%d installs", len(scripts))
	}
	for _, s := range scripts {
		m := moveOf(end, map[string]string{agentID(1): "WS-01", agentID(5): "LNX-01", agentID(12): "WS-12"}[s.AgentID])
		want := map[string]string{agentID(1): "powershell", agentID(5): "shell", agentID(12): "powershell"}[s.AgentID]
		if s.Body.Shell != want || s.Body.Timeout != 600 || s.Body.RunAsUser || m == nil || m.BodySHA256 != BodySHA256(s.Body.Code) {
			t.Errorf("%s: shell %s, sha %v", s.AgentID, s.Body.Shell, m)
		}
		if !strings.Contains(s.Body.Code, "https://rmm.example.net/api/agent/v1/install.ps1") && !strings.Contains(s.Body.Code, "SERVER='https://rmm.example.net'") {
			t.Errorf("the body installs from elsewhere:\n%s", s.Body.Code)
		}
	}

	// Outcomes.
	for host, want := range map[string][2]string{"WS-01": {OutcomeInstalled, ""}, "LNX-01": {OutcomeInstalled, ""}, "WS-06": {OutcomeRefused, ReasonNotOnline},
		"WS-09": {OutcomeRefused, ReasonMovedSite}, "WS-12": {OutcomeFailed, ""}} {
		m := moveOf(end, host)
		if m == nil || m.Outcome != want[0] || m.Reason != want[1] {
			t.Errorf("%s: %+v", host, m)
		}
	}
	big := moveOf(end, "WS-12")
	if len(big.Output) > MaxOutput || !strings.HasPrefix(big.Output, "[…]\n") || !strings.Contains(big.Output, "exit code 5") ||
		strings.Contains(big.Output, fakeKey) || big.ExitCode == nil || *big.ExitCode != 1 {
		t.Errorf("WS-12's output: %d bytes", len(big.Output))
	}
	if f.count(`SELECT max(octet_length(output)) FROM trmm_moves`) > MaxOutput {
		t.Error("an output over 4 KB was stored")
	}

	// Matching: the installer named WS-01's device; LNX-01 matched by token once its serial is known.
	ws, _ := devices.Load("WS-01")
	wsID := uuid.MustParse(ws.(string))
	if moveOf(end, "WS-01").DeviceID == nil || *moveOf(end, "WS-01").DeviceID != wsID ||
		f.text(`SELECT state || ' ' || matched_by FROM trmm_expected_computers WHERE hostname = 'WS-01'`) != "moved installer" ||
		f.text(`SELECT role FROM devices WHERE id = $1`, wsID) != "workstation" {
		t.Error("WS-01 is linked by the installer's answer, and its role set")
	}
	ln, _ := devices.Load("lnx-01")
	lnID := uuid.MustParse(ln.(string))
	if f.text(`SELECT state FROM trmm_expected_computers WHERE hostname = 'LNX-01'`) != "waiting" {
		t.Error("LNX-01 matched without a serial")
	}
	f.inventory(lnID, "SN-LNX-0005")
	prog, err := f.svc.GetProgress(f.ctx, f.super, id)
	if err != nil {
		t.Fatal(err)
	}
	if f.text(`SELECT state || ' ' || matched_by FROM trmm_expected_computers WHERE hostname = 'LNX-01'`) != "moved token" ||
		f.text(`SELECT role FROM devices WHERE id = $1`, lnID) != "server" ||
		f.count(`SELECT count(*) FROM audit_log WHERE action = 'trmm.match'`) != 1 {
		t.Error("LNX-01 matched by the run's token")
	}
	var mainP *ProgressSite
	for i := range prog.Sites {
		if prog.Sites[i].SiteID == f.mainOffice {
			mainP = &prog.Sites[i]
		}
	}
	if mainP == nil || mainP.Counts.Moved != 3 || mainP.Counts.Unreachable != 1 || mainP.Counts.CannotMove != 2 || len(prog.Runs) != 1 {
		t.Errorf("progress %+v", mainP)
	}
	if f.text(`SELECT state FROM trmm_expected_computers WHERE hostname = 'WS-06'`) != "unreachable" {
		t.Error("WS-06 is not reachable")
	}

	// Audit, and the key nowhere.
	var shas map[string]map[string]string
	if err := json.Unmarshal([]byte(f.text(`SELECT details->>'installerSha256' FROM audit_log WHERE action = 'trmm.move'`)), &shas); err != nil ||
		shas[f.mainOffice.String()]["windows"] != moveOf(end, "WS-01").BodySHA256 || shas[f.mainOffice.String()]["linux"] != moveOf(end, "LNX-01").BodySHA256 {
		t.Errorf("the run's audit has the installer's SHA-256: %v %v", shas, err)
	}
	if f.count(`SELECT jsonb_array_length(details->'tokenIds') FROM audit_log WHERE action = 'trmm.move'`) != 2 ||
		f.count(`SELECT count(*) FROM audit_log WHERE action = 'trmm.move.computer'`) != 5 {
		t.Error("the run's audit records")
	}
	dump := f.dump()
	if strings.Contains(dump, fakeKey) || strings.Contains(f.logs.String(), fakeKey) {
		t.Error("the key was stored or logged")
	}
	for _, s := range scripts {
		tok := regexp.MustCompile(`ert_[A-Za-z0-9_-]+`).FindString(s.Body.Code)
		if tok == "" || strings.Contains(dump, tok) || strings.Contains(f.logs.String(), tok) {
			t.Error("a deployment token was stored or logged")
		}
	}
	// A computer that moved is not moved again.
	if _, err := f.svc.MoveConfirmation(f.ctx, f.super, id, []uuid.UUID{f.computer("WS-01")}); kindOf(err) != apperr.KindInvalid {
		t.Errorf("WS-01 again: %v", err)
	}
	// It can be tried again: WS-06 once online.
	f.trmm.setDetail(6, "status", "online")
	again, err := f.svc.MoveConfirmation(f.ctx, f.super, id, []uuid.UUID{f.computer("WS-06")})
	if err != nil {
		t.Fatal(err)
	}
	run2, err := f.svc.StartMove(f.ctx, f.super, id, MoveInput{ComputerIDs: []uuid.UUID{f.computer("WS-06")}, Confirm: again.Sentence, Address: "https://10.1.2.3:8443"}, fakeKey)
	if err != nil {
		t.Fatal(err)
	}
	if m := moveOf(f.waitRun(id, run2.ID), "WS-06"); m.Outcome != OutcomeFailed {
		t.Errorf("WS-06 tried again: %+v", m)
	}
	if s := f.trmm.scriptCalls(); !strings.Contains(s[len(s)-1].Body.Code, "https://10.1.2.3:8443/api/agent/v1/install.ps1") {
		t.Error("the address chosen")
	}
}

func TestMoveRunFourAtOnceAndStop(t *testing.T) {
	f := newFx(t)
	f.trmm.mu.Lock()
	for n := 30; n < 37; n++ {
		a := listAgent(n, fmt.Sprintf("PC-%d", n), "Head Office", "Fabrikam", "windows", "amd64", win11, "online", fmt.Sprintf("SN-PC-%04d", n), "workstation")
		f.trmm.agents[21] = append(f.trmm.agents[21], a)
		f.trmm.details[agentID(n)] = detailOf(a, 21, "Europe/London", manualPolicy)
	}
	f.trmm.hold = make(chan struct{})
	f.trmm.mu.Unlock()
	id := f.imported()
	var chosen []uuid.UUID
	for n := 30; n < 37; n++ {
		chosen = append(chosen, f.computer(fmt.Sprintf("PC-%d", n)))
	}
	conf, err := f.svc.MoveConfirmation(f.ctx, f.super, id, chosen)
	if err != nil {
		t.Fatal(err)
	}
	run, err := f.svc.StartMove(f.ctx, f.super, id, MoveInput{ComputerIDs: chosen, Confirm: conf.Sentence}, fakeKey)
	if err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(20 * time.Second)
	for len(f.trmm.scriptCalls()) < 4 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	time.Sleep(300 * time.Millisecond) // a fifth call would have started by now
	f.trmm.mu.Lock()
	inFlight, maxIn := f.trmm.inFlight, f.trmm.maxInFlight
	f.trmm.mu.Unlock()
	if inFlight != 4 || maxIn != 4 || len(f.trmm.scriptCalls()) != 4 {
		t.Fatalf("%d calls at once (most %d), %d made", inFlight, maxIn, len(f.trmm.scriptCalls()))
	}
	r, err := f.svc.GetRun(f.ctx, f.super, id, run.ID)
	if err != nil || r.State != "running" || !r.KeyHeld || r.KeyUntil == nil || r.Counts[OutcomeCalling] != 4 || r.Counts[OutcomeQueued] != 3 {
		t.Fatalf("running %+v %v", r, err)
	}
	if imp, _ := f.svc.GetImport(f.ctx, f.super, id); imp.ActiveRunID == nil || *imp.ActiveRunID != run.ID {
		t.Error("the import's active run")
	}
	one, err := f.svc.MoveConfirmation(f.ctx, f.super, id, []uuid.UUID{f.computer("WS-01")})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.StartMove(f.ctx, f.super, id, MoveInput{ComputerIDs: []uuid.UUID{f.computer("WS-01")}, Confirm: one.Sentence}, fakeKey); kindOf(err) != apperr.KindConflict {
		t.Errorf("a second run while one runs: %v", err)
	}
	if _, err := f.svc.MoveConfirmation(f.ctx, f.super, id, chosen[:1]); kindOf(err) != apperr.KindConflict {
		t.Errorf("a computer being moved: %v", err)
	}
	if _, err := f.svc.ChooseSites(f.ctx, f.super, id, SiteChoice{SiteIDs: []int64{11}}, fakeKey); kindOf(err) != apperr.KindConflict {
		t.Errorf("sites changed while a run runs: %v", err)
	}
	stopped, err := f.svc.StopMove(f.ctx, f.super, id, run.ID)
	if err != nil || stopped.Counts[OutcomeNotStarted] != 3 || stopped.KeyHeld {
		t.Fatalf("stopped %+v %v", stopped, err)
	}
	close(f.trmm.hold)
	end := f.waitRun(id, run.ID)
	if end.Counts[OutcomeInstalled] != 4 || end.Counts[OutcomeNotStarted] != 3 || end.EndReason != ReasonStopped || end.NeedsKey {
		t.Errorf("end %+v", end)
	}
	if len(f.trmm.scriptCalls()) != 4 {
		t.Error("a computer was called after the stop")
	}
	if f.count(`SELECT count(*) FROM enrollment_tokens WHERE revoked_at IS NULL`) != 0 || f.count(`SELECT count(*) FROM audit_log WHERE action = 'trmm.move.stop'`) != 1 {
		t.Error("the stopped run's token is revoked, and the stop audited")
	}
}

func TestMoveRunWithoutTheKey(t *testing.T) {
	f := newFx(t)
	id := f.imported()
	chosen := []uuid.UUID{f.computer("WS-01"), f.computer("LNX-01"), f.computer("WS-09"), f.computer("WS-12")}
	conf, err := f.svc.MoveConfirmation(f.ctx, f.super, id, chosen)
	if err != nil {
		t.Fatal(err)
	}
	// TRMM refuses the key for Run Script: the run stops and asks for a key.
	f.svc.parallel = 1
	f.trmm.mu.Lock()
	f.trmm.status["/scripts/"+agentID(1)+"/test/"] = http.StatusForbidden
	f.trmm.status["/scripts/"+agentID(5)+"/test/"] = http.StatusForbidden
	f.trmm.status["/scripts/"+agentID(9)+"/test/"] = http.StatusForbidden
	f.trmm.status["/scripts/"+agentID(12)+"/test/"] = http.StatusForbidden
	f.trmm.mu.Unlock()
	run, err := f.svc.StartMove(f.ctx, f.super, id, MoveInput{ComputerIDs: chosen, Confirm: conf.Sentence}, fakeKey)
	if err != nil {
		t.Fatal(err)
	}
	end := f.waitRun(id, run.ID)
	if end.Counts[OutcomeError] != 1 || end.Counts[OutcomeNotStarted] != 3 || end.EndReason != ReasonKeyRefused || !end.NeedsKey {
		t.Errorf("refused %+v", end)
	}
	if n := len(f.trmm.scriptCalls()); n != 0 {
		t.Errorf("%d scripts ran", n)
	}
	// The key's life ends with calls still to make.
	f.trmm.mu.Lock()
	f.trmm.status = map[string]int{}
	f.trmm.hold = make(chan struct{})
	f.trmm.mu.Unlock()
	f.svc.keyLife = 500 * time.Millisecond
	run, err = f.svc.StartMove(f.ctx, f.super, id, MoveInput{ComputerIDs: chosen, Confirm: conf.Sentence}, fakeKey)
	if err != nil {
		t.Fatal(err)
	}
	end = f.waitRun(id, run.ID)
	close(f.trmm.hold)
	if end.Counts[OutcomeNoAnswer] != 1 || end.Counts[OutcomeNotStarted] != 3 || end.EndReason != ReasonKeyExpired || !end.NeedsKey {
		t.Errorf("expired %+v", end)
	}
	if f.count(`SELECT count(*) FROM enrollment_tokens WHERE revoked_at IS NULL`) != 0 {
		t.Error("tokens left")
	}
}

func TestSweepEndsRunsOfAGoneServer(t *testing.T) {
	f := newFx(t)
	id := f.imported()
	ws := f.computer("WS-01")
	tok, _, err := f.agents.CreateImportToken(f.ctx, f.super, f.mainOffice, "", 1, time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	gone := uuid.New()
	f.exec(`INSERT INTO trmm_moves (run_id, import_id, organization_id, site_id, expected_computer_id, trmm_agent_id, hostname, token_id, outcome, heartbeat_at)
		VALUES ($1, $2, $3, $4, $5, $6, 'WS-01', $7, 'calling', now() - interval '10 minutes')`, gone, id, f.contoso, f.mainOffice, ws, agentID(1), tok)
	if err := f.svc.Sweep(f.ctx); err != nil {
		t.Fatal(err)
	}
	r, err := f.svc.GetRun(f.ctx, f.super, id, gone)
	if err != nil || r.State != "ended" || r.Moves[0].Outcome != OutcomeNoAnswer || r.Moves[0].Reason != ReasonServerStopped {
		t.Errorf("swept %+v %v", r, err)
	}
	if f.count(`SELECT count(*) FROM enrollment_tokens WHERE id = $1 AND revoked_at IS NOT NULL`, tok) != 1 {
		t.Error("the gone run's token is revoked")
	}
	// Run stops this server's runs when it ends.
	ctx, cancel := context.WithCancel(f.ctx)
	done := make(chan struct{})
	go func() { f.svc.Run(ctx); close(done) }()
	cancel()
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("Run did not end")
	}
}

func TestConfirmLinkAndCandidates(t *testing.T) {
	f := newFx(t)
	id := f.imported()
	// A device of Main Office with WS-01's host name but another serial; one
	// of another site with LNX-01's serial.
	hostOnly := f.device(f.mainOffice, "ws-01", "SN-SOMETHING-ELSE", "windows")
	other := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Elsewhere') RETURNING id`, f.contoso)
	elsewhere := f.device(other, "LNX-01", "SN-LNX-0005", "linux")
	prog, err := f.svc.GetProgress(f.ctx, f.super, id)
	if err != nil {
		t.Fatal(err)
	}
	var ws, lnx *ProgressComputer
	for _, s := range prog.Sites {
		for i := range s.Computers {
			switch s.Computers[i].Hostname {
			case "WS-01":
				ws = &s.Computers[i]
			case "LNX-01":
				lnx = &s.Computers[i]
			}
		}
	}
	if ws.State != "waiting" || ws.Candidate == nil || ws.Candidate.DeviceID != hostOnly || ws.Candidate.Reason != CandidateHostname {
		t.Errorf("WS-01's candidate %+v", ws.Candidate)
	}
	if lnx.Candidate != nil || lnx.State != "waiting" {
		t.Errorf("nothing is guessed across sites: %+v", lnx)
	}
	if _, err := f.svc.ConfirmLink(f.ctx, f.super, id, f.computer("LNX-01"), elsewhere); kindOf(err) != apperr.KindInvalid {
		t.Errorf("a link across sites: %v", err)
	}
	if _, err := f.svc.ConfirmLink(f.ctx, f.super, id, f.computer("WS-01"), f.srv); kindOf(err) != apperr.KindInvalid {
		t.Errorf("a device another computer has: %v", err)
	}
	pc, err := f.svc.ConfirmLink(f.ctx, f.super, id, f.computer("WS-01"), hostOnly)
	if err != nil || pc.State != "moved" || pc.MatchedBy != "person" || pc.DeviceID == nil || *pc.DeviceID != hostOnly {
		t.Fatalf("linked %+v %v", pc, err)
	}
	if f.text(`SELECT role FROM devices WHERE id = $1`, hostOnly) != "workstation" || f.count(`SELECT count(*) FROM audit_log WHERE action = 'trmm.link'`) != 1 {
		t.Error("the role and the audit")
	}
	if _, err := f.svc.ConfirmLink(f.ctx, f.super, id, f.computer("WS-01"), hostOnly); kindOf(err) != apperr.KindConflict {
		t.Errorf("linked twice: %v", err)
	}
	// A role someone set in EasyRMM is kept.
	f.exec(`UPDATE devices SET role = 'server' WHERE id = $1`, elsewhere)
	f.exec(`UPDATE devices SET site_id = $2 WHERE id = $1`, elsewhere, f.mainOffice)
	if _, err := f.svc.GetProgress(f.ctx, f.super, id); err != nil {
		t.Fatal(err)
	}
	if f.text(`SELECT state || ' ' || matched_by FROM trmm_expected_computers WHERE hostname = 'LNX-01'`) != "moved already" {
		t.Error("LNX-01 matches the device now in its site")
	}
}

func TestPatchPolicies(t *testing.T) {
	f := newFx(t)
	id := f.imported()
	prog, err := f.svc.RefreshPatchPolicies(f.ctx, f.super, id, fakeKey)
	if err != nil {
		t.Fatal(err)
	}
	// SRV-01 moved (it was in EasyRMM already), and TRMM's policy approves updates for it.
	var main *ProgressSite
	for i := range prog.Sites {
		if prog.Sites[i].SiteID == f.mainOffice {
			main = &prog.Sites[i]
		}
	}
	if main == nil || main.Counts.Moved != 1 || main.Counts.PatchedByTRMM != 1 || !strings.Contains(main.WaitingHostnames, "WS-01\n") {
		t.Errorf("progress %+v", main)
	}
	if _, err := f.svc.RefreshPatchPolicies(f.ctx, f.super, id, "WRONGKEY0123456789ABCDEFGHIJKLMN"); code(err) != CodeKeyRefused {
		t.Errorf("a refused key: %v", err)
	}
	items, err := f.svc.ListImports(f.ctx, f.super)
	if err != nil || len(items) != 1 || items[0].ImportedAt == nil || items[0].CreatedBy != "root@example.com" || items[0].Seen.Clients != 2 {
		t.Errorf("list %+v %v", items, err)
	}
}

func TestMoveOutcomesOfTRMMsAnswers(t *testing.T) {
	f := newFx(t)
	// An old TRMM is refused with the version it is, and the refusal audited.
	f.trmm.mu.Lock()
	f.trmm.version = "0.19.2"
	f.trmm.mu.Unlock()
	if _, err := f.svc.Connect(f.ctx, f.super, ConnectInput{Address: fakeAddress}, fakeKey); code(err) != CodeVersion || !strings.Contains(err.Error(), "0.19.2") {
		t.Errorf("an old TRMM: %v", err)
	}
	if _, err := f.svc.Connect(f.ctx, f.super, ConnectInput{Address: fakeAddress}, "WRONGKEY0123456789ABCDEFGHIJKLMN"); code(err) != CodeKeyRefused {
		t.Errorf("a wrong key: %v", err)
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action = 'trmm.connect' AND outcome = 'failure'`) != 2 || f.count(`SELECT count(*) FROM trmm_imports`) != 0 {
		t.Error("refused connections are audited and begin nothing")
	}
	f.trmm.mu.Lock()
	f.trmm.version = "v1.6.1"
	f.trmm.mu.Unlock()
	id := f.imported()
	// Another site's device, which an installer answer names.
	other := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Elsewhere') RETURNING id`, f.contoso)
	elsewhere := f.device(other, "ELSEWHERE-01", "SN-ELSE-0001", "windows")
	f.trmm.answer = func(agent string, _ scriptRequest) (int, any) {
		switch agent {
		case agentID(1):
			return http.StatusOK, "timeout"
		case agentID(5):
			return http.StatusOK, "natsdown"
		case agentID(12):
			return http.StatusOK, map[string]any{"stdout": "Already enrolled with https://rmm.example.net as device " + elsewhere.String() + ".\n", "retcode": 0}
		}
		return http.StatusOK, map[string]any{"detail": "no retcode"}
	}
	f.trmm.mu.Lock()
	delete(f.trmm.details, agentID(9)) // WS-09 is gone from TRMM
	f.trmm.mu.Unlock()
	chosen := []uuid.UUID{f.computer("WS-01"), f.computer("LNX-01"), f.computer("WS-09"), f.computer("WS-12")}
	conf, err := f.svc.MoveConfirmation(f.ctx, f.super, id, chosen)
	if err != nil {
		t.Fatal(err)
	}
	run, err := f.svc.StartMove(f.ctx, f.super, id, MoveInput{ComputerIDs: chosen, Confirm: conf.Sentence}, fakeKey)
	if err != nil {
		t.Fatal(err)
	}
	end := f.waitRun(id, run.ID)
	for host, want := range map[string][2]string{"WS-01": {OutcomeNoAnswer, ReasonTRMMTimeout}, "LNX-01": {OutcomeUnreachable, ReasonNATSDown},
		"WS-09": {OutcomeRefused, ReasonGoneFromTRMM}, "WS-12": {OutcomeAlready, ReasonDeviceElsewhere}} {
		if m := moveOf(end, host); m == nil || m.Outcome != want[0] || m.Reason != want[1] {
			t.Errorf("%s: %+v", host, m)
		}
	}
	if moveOf(end, "WS-12").DeviceID != nil || f.text(`SELECT state FROM trmm_expected_computers WHERE hostname = 'WS-12'`) != "waiting" {
		t.Error("nothing is linked across sites")
	}
	for _, host := range []string{"WS-01", "LNX-01"} {
		if f.text(`SELECT state FROM trmm_expected_computers WHERE hostname = $1`, host) != "unreachable" {
			t.Errorf("%s is not reachable", host)
		}
	}
	// A computer whose platform changed in TRMM, and an answer without a code.
	f.trmm.setDetail(1, "plat", "darwin")
	f.trmm.setDetail(1, "status", "online")
	chosen = []uuid.UUID{f.computer("WS-01"), f.computer("WS-12")}
	conf, err = f.svc.MoveConfirmation(f.ctx, f.super, id, chosen)
	if err != nil {
		t.Fatal(err)
	}
	f.trmm.mu.Lock()
	f.trmm.answer = func(string, scriptRequest) (int, any) { return http.StatusOK, map[string]any{"detail": "no retcode"} }
	f.trmm.mu.Unlock()
	run, err = f.svc.StartMove(f.ctx, f.super, id, MoveInput{ComputerIDs: chosen, Confirm: conf.Sentence}, fakeKey)
	if err != nil {
		t.Fatal(err)
	}
	end = f.waitRun(id, run.ID)
	if m := moveOf(end, "WS-01"); m.Outcome != OutcomeRefused || m.Reason != ReasonPlatform ||
		f.text(`SELECT state FROM trmm_expected_computers WHERE hostname = 'WS-01'`) != "cannot_move" {
		t.Errorf("WS-01 on another platform: %+v", m)
	}
	if m := moveOf(end, "WS-12"); m.Outcome != OutcomeError || m.Reason != ReasonTRMMAnswer {
		t.Errorf("an answer without a code: %+v", m)
	}
}
