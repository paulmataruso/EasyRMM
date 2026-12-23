//go:build integration

package reports

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"reflect"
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
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type fixture struct {
	t                *testing.T
	ctx              context.Context
	db               *database.DB
	svc              *Service
	acme, hq, branch uuid.UUID
	globex, plant    uuid.UUID
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB}
	f.svc = New(inst.DB, audit.New(inst.DB, nil))
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.hq = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.acme)
	f.branch = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, f.acme)
	f.globex = f.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	f.plant = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Plant') RETURNING id`, f.globex)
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

func (f *fixture) str(sql string, args ...any) string {
	f.t.Helper()
	var s string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&s) }); err != nil {
		f.t.Fatal(err)
	}
	return s
}

func (f *fixture) user(email string, as ...rbac.Assignment) access.Caller {
	f.t.Helper()
	id := f.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	p, err := rbac.NewPrincipal(id, as)
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email})
}

// device adds a device with an agent that last checked in seen ago, or a
// remote-only device when platform is empty.
func (f *fixture) device(org, site uuid.UUID, name, platform string, seen time.Duration) uuid.UUID {
	f.t.Helper()
	if platform == "" {
		return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, last_seen_at) VALUES ($1, $2, $3, lower($3), 'other', now() - $4::interval) RETURNING id`,
			org, site, name, seen.String())
	}
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, os_description, agent_public_key, agent_version, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, $3, lower($3), $4, $5, $6, '1.4.0', now() - interval '30 days', now() - $7::interval) RETURNING id`,
		org, site, name, platform, map[string]string{"linux": "Debian GNU/Linux 13 (trixie)", "windows": "Windows Server 2025 Standard"}[platform], key, seen.String())
}

func (f *fixture) inventory(device uuid.UUID, inv agentproto.Inventory) {
	f.t.Helper()
	b, _ := json.Marshal(inv)
	f.exec(`INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('a', 64), $2)`, device, b)
}

func (f *fixture) software(device uuid.UUID, pkgs ...string) {
	f.t.Helper()
	for _, p := range pkgs {
		name, version, _ := strings.Cut(p, "=")
		f.exec(`INSERT INTO device_software (device_id, name, version, arch, publisher) VALUES ($1, $2, $3, 'amd64', '')`, device, name, version)
	}
}

func (f *fixture) metrics(device uuid.UUID, cpu float64, memUsed int64, fss ...agentproto.Filesystem) {
	f.t.Helper()
	b, _ := json.Marshal(fss)
	f.exec(`INSERT INTO device_metrics (device_id, at, cpu_percent, memory_total, memory_used, swap_total, swap_used, load1, load5, load15, uptime_seconds, processes, filesystems)
		VALUES ($1, now(), $2, 1000, $3, 0, 0, 0, 0, 0, 172800, 100, $4)`, device, cpu, memUsed, b)
}

func (f *fixture) alert(device uuid.UUID, name, kind, severity string, value float64, opened time.Duration, resolved bool) {
	f.t.Helper()
	if resolved {
		f.exec(`INSERT INTO alerts (device_id, name, kind, minutes, severity, status, value, last_value, opened_at, resolved_at, resolved_by_label, resolution)
			VALUES ($1, $2, $3, 5, $4, 'resolved', $5, $5, now() - $6::interval, now() - $6::interval + interval '90 minutes', 'tess@example.com', 'manual')`,
			device, name, kind, severity, value, opened.String())
		return
	}
	f.exec(`INSERT INTO alerts (device_id, name, kind, minutes, severity, value, last_value, opened_at) VALUES ($1, $2, $3, 5, $4, $5, $5, now() - $6::interval)`,
		device, name, kind, severity, value, opened.String())
}

func column(rep *Report, key string) []any {
	i := slices.IndexFunc(rep.Columns, func(c Column) bool { return c.Key == key })
	out := []any{}
	for _, r := range rep.Rows {
		out = append(out, r[i])
	}
	return out
}

// columns gives, for each row, the values of the columns named.
func columns(rep *Report, keys ...string) [][]any {
	out := make([][]any, len(rep.Rows))
	for r, row := range rep.Rows {
		for _, k := range keys {
			i := slices.IndexFunc(rep.Columns, func(c Column) bool { return c.Key == k })
			out[r] = append(out[r], row[i])
		}
	}
	return out
}

func TestReports(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	acmeAdmin := f.user("acme@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	hqTech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})

	web := f.device(f.acme, f.hq, "WEB-01", "linux", time.Minute)
	db := f.device(f.acme, f.hq, "DB-01", "linux", 10*24*time.Hour)
	desk := f.device(f.acme, f.branch, "=DESK-01", "windows", time.Minute)
	f.device(f.acme, f.branch, "PRINTER", "", 40*24*time.Hour)
	plant := f.device(f.globex, f.plant, "PLANT-01", "linux", time.Minute)

	f.inventory(web, agentproto.Inventory{
		System: agentproto.SystemInfo{Manufacturer: "Dell Inc.", Model: "PowerEdge R650", Serial: "ABC123"},
		CPU:    agentproto.CPUInfo{Model: "Xeon Silver 4314", Cores: 16, Threads: 32},
		Memory: 64 << 30,
		Disks:  []agentproto.Disk{{Name: "sda", SizeBytes: 480 << 30}, {Name: "sdb", SizeBytes: 32 << 30, Removable: true}},
		Interfaces: []agentproto.Interface{
			{Name: "lo", Addresses: []string{"127.0.0.1/8"}},
			{Name: "eth0", Addresses: []string{"192.0.2.10/24", "fe80::1/64"}},
		},
	})
	f.software(web, "openssl=3.5.1-1", "nginx=1.26.3-3", "jq=1.7.1-6")
	f.software(db, "openssl=3.0.15-1", "postgresql-18=18.1-1")
	f.software(desk, "7-Zip 24.08 (x64)=24.08")
	f.software(plant, "openssl=3.5.1-1")
	f.metrics(web, 12.34, 250, agentproto.Filesystem{Mount: "/", TotalBytes: 100 << 30, UsedBytes: 40 << 30}, agentproto.Filesystem{Mount: "/var", TotalBytes: 200 << 30, UsedBytes: 190 << 30})
	f.metrics(db, 80, 900, agentproto.Filesystem{Mount: "/", TotalBytes: 100 << 30, UsedBytes: 50 << 30})
	// Hardware health: web has a failing disk (its own self-test failed), a healthy one that passed its test,
	// a disk no longer listed, and two batteries; db has no hardware reading at all.
	for _, d := range []struct {
		name, state, judged, facts string
		missing                    bool
	}{
		{"sda", "failing", "failing", `[{"name":"temperature","state":"healthy","value":41},{"name":"selfTest","state":"failing","value":1}]`, false},
		{"sdb", "healthy", "healthy", `[{"name":"temperature","state":"healthy","value":47},{"name":"selfTest","state":"healthy","value":0}]`, false},
		{"sdc", "healthy", "healthy", `[{"name":"temperature","state":"healthy","value":99},{"name":"selfTest","state":"failing","value":1}]`, true},
	} {
		f.exec(`INSERT INTO device_disk_health (device_id, disk_key, unstable, name, model, serial, state, reason, detail, read_at, received_at,
				protocol, route, facts, attributes, judged_level, judged_reason, judged_detail, judged_at, missing_since)
			VALUES ($1, easyrmm_disk_key($2, 'M', $2), false, $2, 'M', $2, 'unknown', '', '', now(), now(), 'ata', 'sg', $3::jsonb, '[]',
				$4, '', '', now(), CASE WHEN $5 THEN now() END)`, web, d.name, d.facts, d.judged, d.missing)
	}
	for _, b := range []struct {
		key   string
		wear  float64
		state string
	}{{"", 0, "reported"}, {"BAT0", 12, "healthy"}, {"BAT1", 44, "warning"}} {
		f.exec(`INSERT INTO device_hardware_items (device_id, kind, item_key, label, state, reason, detail, facts, metric, received_at)
			VALUES ($1, 'battery', $2, $2, $3, '', '', '{}', CASE WHEN $2 = '' THEN NULL ELSE $4::double precision END, now())`, web, b.key, b.state, b.wear)
	}
	f.alert(web, "Disk nearly full", "disk", "critical", 95.4, 2*time.Hour, false)
	f.alert(db, "Offline", "offline", "warning", 12, 3*24*time.Hour, true)
	f.alert(db, "Old", "cpu", "warning", 99, 60*24*time.Hour, true)
	f.alert(plant, "Globex disk", "disk", "critical", 91, time.Hour, false)

	// Device inventory: everything the caller can see, in name order.
	rep, err := f.svc.Run(f.ctx, admin, "devices", Query{}, PreviewRows)
	if err != nil {
		t.Fatal(err)
	}
	if rep.Title != "Device inventory" || rep.Total != 5 || len(rep.Rows) != 5 || rep.Truncated {
		t.Fatalf("devices: %+v", rep)
	}
	if got := column(rep, "device"); !slices.Equal(got, []any{"=DESK-01", "PRINTER", "DB-01", "WEB-01", "PLANT-01"}) {
		t.Errorf("order %v", got)
	}
	w := rep.Rows[3]
	if want := []any{"Acme", "HQ", "WEB-01", "web-01", "Linux", "Debian GNU/Linux 13 (trixie)", true}; !slices.Equal(w[:7], want) {
		t.Errorf("web row %v", w[:7])
	}
	if want := []any{"1.4.0", "Dell Inc.", "PowerEdge R650", "ABC123", "Xeon Silver 4314", 16, 64.0, 480.0, "192.0.2.10"}; !slices.Equal(w[8:17], want) {
		t.Errorf("web inventory %v", w[8:17])
	}
	if p := rep.Rows[1]; p[4] != "Other" || p[6] != false || p[8] != "" || p[13] != nil || p[17] != nil {
		t.Errorf("printer row %v", p)
	}

	// Scope: an organization's administrator sees its devices only; a site's
	// technician, the site's.
	rep, _ = f.svc.Run(f.ctx, acmeAdmin, "devices", Query{}, PreviewRows)
	if rep.Total != 4 {
		t.Errorf("Acme admin sees %d devices", rep.Total)
	}
	rep, _ = f.svc.Run(f.ctx, hqTech, "devices", Query{}, PreviewRows)
	if got := column(rep, "device"); !slices.Equal(got, []any{"DB-01", "WEB-01"}) {
		t.Errorf("HQ technician sees %v", got)
	}
	rep, _ = f.svc.Run(f.ctx, admin, "devices", Query{OrganizationID: f.acme, Platform: "windows"}, PreviewRows)
	if got := column(rep, "device"); !slices.Equal(got, []any{"=DESK-01"}) {
		t.Errorf("Acme's Windows devices %v", got)
	}
	rep, _ = f.svc.Run(f.ctx, admin, "devices", Query{Search: "web"}, 0)
	if rep.Total != 1 || len(rep.Rows) != 0 {
		t.Errorf("kept nothing yet counted %d", rep.Total)
	}

	// Installed software, by package name.
	rep, err = f.svc.Run(f.ctx, admin, "software", Query{Search: "OPENSSL"}, PreviewRows)
	if err != nil {
		t.Fatal(err)
	}
	if got := column(rep, "device"); !slices.Equal(got, []any{"DB-01", "WEB-01", "PLANT-01"}) {
		t.Errorf("openssl on %v", got)
	}
	if got := column(rep, "version"); !slices.Equal(got, []any{"3.0.15-1", "3.5.1-1", "3.5.1-1"}) {
		t.Errorf("openssl versions %v", got)
	}
	rep, _ = f.svc.Run(f.ctx, admin, "software", Query{SiteID: f.hq}, PreviewRows)
	if rep.Total != 5 {
		t.Errorf("HQ has %d packages", rep.Total)
	}
	rep, _ = f.svc.Run(f.ctx, admin, "software", Query{Search: "%"}, PreviewRows)
	if rep.Total != 0 {
		t.Errorf("a literal %% matched %d", rep.Total)
	}

	// Device health: the fullest filesystem, and the filters.
	rep, err = f.svc.Run(f.ctx, admin, "health", Query{OrganizationID: f.acme}, PreviewRows)
	if err != nil {
		t.Fatal(err)
	}
	if rep.Total != 4 {
		t.Fatalf("health rows %d", rep.Total)
	}
	w = rep.Rows[3]
	if want := []any{"WEB-01", "Linux", true}; !slices.Equal(w[2:5], want) {
		t.Errorf("web health %v", w[2:5])
	}
	if want := []any{12.3, 25.0, "/var", 95.0, 10.0, 2.0}; !slices.Equal(w[6:12], want) {
		t.Errorf("web measurements %v", w[6:12])
	}
	// Hardware columns: the worst disk state,
	// the count of failing or warning disks, the hottest and the self-test of the disks still listed,
	// and the most worn battery. A device with no reading has them empty.
	hw := columns(rep, "diskHealth", "disksBad", "hottestDisk", "selfTest", "hardwareHealth", "batteryWear")
	if want := []any{"Failing", int64(1), int64(47), "Failed", "Warning", 44.0}; !slices.Equal(hw[3], want) {
		t.Errorf("web hardware columns %v, want %v", hw[3], want)
	}
	for _, i := range []int{0, 1, 2} {
		if want := []any{"", nil, nil, "", "", nil}; !slices.Equal(hw[i], want) {
			t.Errorf("row %d hardware columns %v, want empty", i, hw[i])
		}
	}
	rep, _ = f.svc.Run(f.ctx, admin, "health", Query{OrganizationID: f.acme, DiskPercent: 90}, PreviewRows)
	if got := column(rep, "device"); !slices.Equal(got, []any{"WEB-01"}) {
		t.Errorf("disks at least 90%% full: %v", got)
	}
	rep, _ = f.svc.Run(f.ctx, admin, "health", Query{OfflineDays: 7}, PreviewRows)
	if got := column(rep, "device"); !slices.Equal(got, []any{"PRINTER", "DB-01"}) {
		t.Errorf("offline a week: %v", got)
	}

	// Alert history: the period, newest first; severity.
	rep, err = f.svc.Run(f.ctx, admin, "alerts", Query{}, PreviewRows)
	if err != nil {
		t.Fatal(err)
	}
	if got := column(rep, "alert"); !slices.Equal(got, []any{"Globex disk", "Disk nearly full", "Offline"}) {
		t.Errorf("alerts %v", got)
	}
	a := rep.Rows[2]
	if want := []any{"Offline", "Warning", "Resolved", "offline 12 min", 1.5}; !slices.Equal(a[5:10], want) {
		t.Errorf("resolved alert %v", a[5:10])
	}
	if a[12] != "Resolved by tess@example.com" || a[11] == nil {
		t.Errorf("resolution %v %v", a[11], a[12])
	}
	if open := rep.Rows[1]; open[7] != "Open" || open[8] != "95%" || open[11] != nil || open[12] != "" {
		t.Errorf("open alert %v", open)
	}
	rep, _ = f.svc.Run(f.ctx, admin, "alerts", Query{Days: 90, Severity: "warning"}, PreviewRows)
	if got := column(rep, "alert"); !slices.Equal(got, []any{"Offline", "Old"}) {
		t.Errorf("warnings in 90 days: %v", got)
	}
	rep, _ = f.svc.Run(f.ctx, acmeAdmin, "alerts", Query{}, PreviewRows)
	if rep.Total != 2 {
		t.Errorf("Acme admin sees %d alerts", rep.Total)
	}

	// Refusals.
	if _, err := f.svc.Run(f.ctx, admin, "payroll", Query{}, PreviewRows); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("unknown report: %v", err)
	}
	nobody := f.user("nobody@example.com")
	if _, err := f.svc.Run(f.ctx, nobody, "devices", Query{}, PreviewRows); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("no role: %v", err)
	}
	if _, err := f.svc.Run(f.ctx, admin, "devices", Query{Platform: "beos"}, PreviewRows); err == nil {
		t.Error("an odd platform was accepted")
	}

	// An export is audited with its filters and size.
	rep, err = f.svc.Export(f.ctx, acmeAdmin, "software", Query{OrganizationID: f.acme, Search: "openssl"})
	if err != nil || rep.Total != 2 {
		t.Fatalf("export %v %+v", err, rep)
	}
	details := f.str(`SELECT details::text FROM audit_log WHERE action = 'report.export' AND organization_id = $1`, f.acme)
	for _, s := range []string{`"report": "software"`, `"rows": 2`, `"q": "openssl"`, `"truncated": false`} {
		if !strings.Contains(details, s) {
			t.Errorf("audit %s lacks %s", details, s)
		}
	}
	// An export across organizations is recorded under each of them, with
	// its own rows; the site only where all its rows share one.
	if _, err := f.svc.Export(f.ctx, admin, "alerts", Query{Days: 7}); err != nil {
		t.Fatal(err)
	}
	if n := f.str(`SELECT count(*)::text FROM audit_log WHERE action = 'report.export'`); n != "3" {
		t.Errorf("%s export entries", n)
	}
	got := f.str(`SELECT string_agg(o.name || ':' || coalesce(s.name, '-') || ':' || (a.details->>'rows') || '/' || (a.details->>'totalRows'), ',' ORDER BY o.name)
		FROM audit_log a JOIN organizations o ON o.id = a.organization_id LEFT JOIN sites s ON s.id = a.site_id
		WHERE a.action = 'report.export' AND a.target_id = 'alerts'`)
	if got != "Acme:HQ:2/3,Globex:Plant:1/3" {
		t.Errorf("alert export entries %s", got)
	}

	// The organization in the request is a filter, not where the entry is
	// filed: asking for another organization's data takes none of it, and
	// is recorded at platform level, not in that organization's log.
	rep, err = f.svc.Export(f.ctx, acmeAdmin, "devices", Query{OrganizationID: f.globex, Search: "a note for Globex"})
	if err != nil || rep.Total != 0 {
		t.Fatalf("export of another organization %v %+v", err, rep)
	}
	if n := f.str(`SELECT count(*)::text FROM audit_log WHERE action = 'report.export' AND organization_id = $1`, f.globex); n != "1" {
		t.Errorf("%s entries in Globex's log", n)
	}
	if d := f.str(`SELECT details::text FROM audit_log WHERE action = 'report.export' AND target_id = 'devices' AND organization_id IS NULL`); !strings.Contains(d, `"organizationId": "`+f.globex.String()+`"`) || !strings.Contains(d, `"rows": 0`) {
		t.Errorf("empty export entry %s", d)
	}
	if _, err := f.svc.Export(f.ctx, admin, "nope", Query{}); err == nil {
		t.Error("exported an unknown report")
	}
}

// TestReportLimitsAndChecks covers what built-in roles and small fleets do
// not reach: the permission check behind the data scope, the row limit, and
// measurements without filesystems.
func TestReportLimitsAndChecks(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	a := f.device(f.acme, f.hq, "A-01", "linux", time.Minute)
	b := f.device(f.acme, f.hq, "B-01", "linux", time.Minute)
	g := f.device(f.globex, f.plant, "G-01", "windows", time.Minute)
	f.metrics(a, 5, 100)
	for _, d := range []uuid.UUID{a, b, g} {
		f.software(d, "curl=8.14", "zlib=1.3")
		f.alert(d, "Busy", "cpu", "warning", 97, time.Hour, false)
	}
	f.exec(`INSERT INTO contacts (organization_id, site_id, name) VALUES ($1, NULL, 'Ann Example'), ($1, $2, 'Bob Example'), ($3, $4, 'Gail Example')`,
		f.acme, f.hq, f.globex, f.plant)
	f.complianceResult(f.acme, a, "c.one", "in_place", "1 day")
	f.complianceResult(f.acme, b, "c.one", "in_place", "1 day")
	f.complianceResult(f.globex, g, "c.one", "in_place", "1 day")
	f.disk(a, "a", "sda", "healthy", false)
	f.disk(b, "a", "sda", "healthy", false)
	f.disk(g, "a", "sda", "healthy", false)

	// Rows are checked against the caller's permissions even when the data
	// scope would let them through.
	acme := f.user("acme@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	wide := access.User(acme.Principal, database.System, acme.Actor)
	for _, name := range dbReports() {
		rep, err := f.svc.Run(f.ctx, wide, name, Query{}, PreviewRows)
		if err != nil {
			t.Fatal(err)
		}
		for _, r := range rep.Rows {
			if slices.Contains(r, any("G-01")) || slices.Contains(r, any("Globex")) {
				t.Errorf("%s: a Globex row reached an Acme administrator: %v", name, r)
			}
		}
	}

	// A device measured without filesystems has no fullest one.
	rep, _ := f.svc.Run(f.ctx, admin, "health", Query{SiteID: f.hq}, PreviewRows)
	if r := rep.Rows[0]; r[2] != "A-01" || r[6] != 5.0 || r[7] != 10.0 || r[8] != "" || r[9] != nil || r[10] != nil {
		t.Errorf("health without filesystems %v", r)
	}
	if rep, _ := f.svc.Run(f.ctx, admin, "health", Query{SiteID: f.hq, DiskPercent: 1}, PreviewRows); rep.Total != 0 {
		t.Errorf("%d devices with a disk at least 1%% full", rep.Total)
	}

	// Past the limit a report stops and says so.
	maxRows = 2
	t.Cleanup(func() { maxRows = MaxRows })
	for _, name := range dbReports() {
		// Its rows are totals of whole months; TestDeviceCountsReport has them.
		if name == "device-counts" {
			continue
		}
		rep, err := f.svc.Run(f.ctx, admin, name, Query{}, PreviewRows)
		if err != nil {
			t.Fatal(err)
		}
		if rep.Total != 2 || len(rep.Rows) != 2 || !rep.Truncated {
			t.Errorf("%s past the limit: total %d, %d rows, truncated %v", name, rep.Total, len(rep.Rows), rep.Truncated)
		}
	}
	rep, err := f.svc.Export(f.ctx, admin, "software", Query{OrganizationID: f.acme, SiteID: f.hq, Platform: "linux"})
	if err != nil || !rep.Truncated {
		t.Fatalf("export %v %+v", err, rep)
	}
	details := f.str(`SELECT details::text FROM audit_log WHERE action = 'report.export'`)
	for _, s := range []string{`"truncated": true`, `"siteId": "` + f.hq.String() + `"`, `"platform": "linux"`} {
		if !strings.Contains(details, s) {
			t.Errorf("audit %s lacks %s", details, s)
		}
	}
	if _, err := f.svc.Export(f.ctx, admin, "health", Query{OfflineDays: 3}); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(f.str(`SELECT details::text FROM audit_log WHERE action = 'report.export' AND target_id = 'health'`), `"offlineDays": 3`) {
		t.Error("the health export's filters are not audited")
	}
}

// dbReports are the reports read from EasyRMM's database. The patch reports
// come from EasyPatch, and the easypatch package tests them with it.
func dbReports() []string {
	var out []string
	for _, n := range Names() {
		if definitions[n].patch == nil {
			out = append(out, n)
		}
	}
	return out
}

// TestContactsReport covers the customer record's contacts as a report
// (ADR-0066): their order, who reads which, the search, and the export's
// audit entry, which never holds a contact's details.
func TestContactsReport(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	f.exec(`INSERT INTO contacts (organization_id, site_id, name, job_title, email, office_phone, mobile_phone, priority, emergency, note) VALUES
		($1, NULL, 'Zoe Owner', 'Director', 'zoe@example.com', '+1 555 0100', '', 'primary', true, 'Calls back'),
		($1, NULL, 'Al Accounts', '', 'al@example.com', '', '', 'none', false, ''),
		($1, $2, 'Hal Desk', '', 'hal@example.com', '', '+1 555 0101', 'secondary', false, ''),
		($1, $3, 'Bea Branch', '', '', '', '', 'primary', false, ''),
		($4, $5, 'Gus Plant', '', 'gus@example.com', '', '', 'none', false, '')`,
		f.acme, f.hq, f.branch, f.globex, f.plant)

	rep, err := f.svc.Run(f.ctx, admin, "contacts", Query{}, PreviewRows)
	if err != nil {
		t.Fatal(err)
	}
	// The organization's own first, the primary first; then each site by name.
	if got := column(rep, "name"); !slices.Equal(got, []any{"Zoe Owner", "Al Accounts", "Bea Branch", "Hal Desk", "Gus Plant"}) {
		t.Errorf("order %v", got)
	}
	if r := rep.Rows[0]; r[0] != "Acme" || r[1] != "" || r[3] != "Director" || r[4] != "zoe@example.com" || r[5] != "+1 555 0100" ||
		r[7] != "Primary" || r[8] != true || r[9] != "Calls back" {
		t.Errorf("an organization's contact %v", r)
	}
	if r := rep.Rows[3]; r[1] != "HQ" || r[6] != "+1 555 0101" || r[7] != "Secondary" || r[8] != false {
		t.Errorf("a site's contact %v", r)
	}
	if got := column(rep, "priority")[1]; got != "" {
		t.Errorf("no priority shows as %q", got)
	}

	// Search reads names and email addresses; filters narrow to a level.
	for q, want := range map[Query][]any{
		{Search: "HAL@"}:                           {"Hal Desk"},
		{Search: "bea"}:                            {"Bea Branch"},
		{OrganizationID: f.globex}:                 {"Gus Plant"},
		{OrganizationID: f.acme, SiteID: f.branch}: {"Bea Branch"},
	} {
		rep, err := f.svc.Run(f.ctx, admin, "contacts", q, PreviewRows)
		if err != nil {
			t.Fatal(err)
		}
		if got := column(rep, "name"); !slices.Equal(got, want) {
			t.Errorf("%+v: %v, want %v", q, got, want)
		}
	}

	// A site's people read their site's contacts, not the organization's
	// own; another organization's administrator reads none of Acme's.
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	rep, err = f.svc.Run(f.ctx, tech, "contacts", Query{}, PreviewRows)
	if err != nil {
		t.Fatal(err)
	}
	if got := column(rep, "name"); !slices.Equal(got, []any{"Hal Desk"}) {
		t.Errorf("a site's technician reads %v", got)
	}
	globex := f.user("globex@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.globex})
	rep, err = f.svc.Run(f.ctx, globex, "contacts", Query{OrganizationID: f.acme}, PreviewRows)
	if err != nil || rep.Total != 0 {
		t.Errorf("another organization's administrator reads Acme's contacts: %v %+v", err, rep)
	}

	// Exporting is recorded once per organization, without a contact's
	// name, address or number, nor the search, which here is an email
	// address (M1): only that there was one.
	if _, err := f.svc.Export(f.ctx, admin, "contacts", Query{Search: "example"}); err != nil {
		t.Fatal(err)
	}
	if n := f.str(`SELECT count(*)::text FROM audit_log WHERE action = 'report.export' AND target_id = 'contacts'`); n != "2" {
		t.Errorf("%s export entries, want one per organization", n)
	}
	if _, err := f.svc.Export(f.ctx, admin, "contacts", Query{Search: "zoe@example.com"}); err != nil {
		t.Fatal(err)
	}
	details := f.str(`SELECT string_agg(details::text, ' ') FROM audit_log WHERE action = 'report.export' AND target_id = 'contacts'`)
	for _, leak := range []string{"Zoe", "zoe", "555", "Calls back", `"q"`, "example"} {
		if strings.Contains(details, leak) {
			t.Errorf("the export's audit entry holds %q: %s", leak, details)
		}
	}
	if n := f.str(`SELECT count(*)::text FROM audit_log WHERE action = 'report.export' AND target_id = 'contacts' AND details->>'searched' = 'true'`); n != "3" {
		t.Errorf("%s export entries say a search was used, want 3", n)
	}
}

// TestDeviceSearchStaysOutOfTheAuditLog checks that a device report's
// search, often a person's name in a device's, is not recorded word for
// word (M1), while a search of package names still is.
func TestDeviceSearchStaysOutOfTheAuditLog(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	for name, private := range map[string]bool{"devices": true, "software": false, "contacts": true} {
		if _, err := f.svc.Export(f.ctx, admin, name, Query{Search: "jane.doe"}); err != nil {
			t.Fatal(err)
		}
		details := f.str(`SELECT details::text FROM audit_log WHERE action = 'report.export' AND target_id = $1`, name)
		if strings.Contains(details, "jane.doe") == private {
			t.Errorf("%s: %s", name, details)
		}
		if strings.Contains(details, `"searched": true`) != private {
			t.Errorf("%s does not say a search was used: %s", name, details)
		}
	}
}

// ADR-0118: the warranty and lifecycle report, its filters and its sources.
func TestLifecycleReport(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	web := f.device(f.acme, f.hq, "WEB-01", "linux", time.Minute)
	f.device(f.acme, f.hq, "DB-01", "linux", time.Minute)
	asset := f.id(`INSERT INTO assets (organization_id, site_id, device_id, manufacturer, warranty_expiry, os_eol_date)
		VALUES ($1, $2, $3, 'Dell Inc.', current_date - 1, current_date + 400) RETURNING id`, f.acme, f.hq, web)
	f.exec(`INSERT INTO asset_field_values (asset_id, organization_id, field, source, value) VALUES ($1, $2, 'warranty_expiry', 'vendor', '2020-01-01')`, asset, f.acme)

	rep, err := f.svc.Run(f.ctx, admin, "lifecycle", Query{}, PreviewRows)
	if err != nil {
		t.Fatal(err)
	}
	got := columns(rep, "device", "warranty", "warrantySource", "support")
	want := [][]any{{"DB-01", "Unknown", "", "Unknown"}, {"WEB-01", "Expired", "Maker's service", "Supported"}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("rows %v", got)
	}
	for _, q := range []Query{{Warranty: "expired"}, {Support: "supported"}} {
		rep, err = f.svc.Run(f.ctx, admin, "lifecycle", q, PreviewRows)
		if err != nil || rep.Total != 1 {
			t.Fatalf("%+v: %v", q, err)
		}
	}
	if _, err := f.svc.Run(f.ctx, admin, "lifecycle", Query{Warranty: "old"}, PreviewRows); err == nil {
		t.Error("an unknown filter was accepted")
	}
}
