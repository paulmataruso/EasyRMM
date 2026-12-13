//go:build integration

package ntp_test

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/ntp"
)

// The NTP alerts, from the snapshot of ntp.status, through the real evaluator and the module gate, on real PostgreSQL. NTP is a
// module with no role: a Windows computer that has reported none gets its alerts all the same, and a Linux one gets none.

type fx struct {
	t        *testing.T
	ctx      context.Context
	db       *database.DB
	mods     *modules.Service
	mon      *monitoring.Service
	acme, hq uuid.UUID
	admin    access.Caller
}

func newFx(t *testing.T) *fx {
	t.Helper()
	inst := testdb.New(t)
	f := &fx{t: t, ctx: context.Background(), db: inst.DB}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	au := audit.New(inst.DB, nil)
	f.mods = modules.New(inst.DB, au, log)
	f.mon = monitoring.New(inst.DB, au, 30*24*time.Hour, 7*24*time.Hour, log)
	f.mon.FollowServing(func() (time.Time, bool) { return time.Now().Add(-24 * time.Hour), true })
	if err := monitoring.RegisterModuleAlerts(ntp.AlertKinds()); err != nil {
		t.Fatal(err)
	}
	f.mon.UseModules(f.mods)
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.hq = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.acme)
	uid := f.id(`INSERT INTO users (email, display_name) VALUES ('oa@example.com', 'oa') RETURNING id`)
	p, err := rbac.NewPrincipal(uid, []rbac.Assignment{{Role: rbac.RoleSuperAdmin}})
	if err != nil {
		t.Fatal(err)
	}
	f.admin = access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: uid, Label: "oa@example.com"})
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

func (f *fx) str(sql string, args ...any) string {
	f.t.Helper()
	var s string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&s) }); err != nil {
		f.t.Fatal(err)
	}
	return s
}

// device enrolls a Windows computer that has reported no role at all.
func (f *fx) device(name, platform string) uuid.UUID {
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, $3, $3, $4, $5, now() - interval '1 day', now()) RETURNING id`, f.acme, f.hq, name, platform, key)
}

// snapshot stores an ntp.status result taken ago minutes ago.
func (f *fx) snapshot(dev uuid.UUID, ago int, st ntp.Status) {
	f.t.Helper()
	b, err := json.Marshal(st)
	if err != nil {
		f.t.Fatal(err)
	}
	f.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, data)
		VALUES ($1, 'ntp', 'ntp.status', '', now() - make_interval(mins => $2), $3)
		ON CONFLICT (device_id, action, params_hash) DO UPDATE SET taken_at = excluded.taken_at, data = excluded.data`, dev, ago, b)
}

func status(state, source string, offsetMs *float64) ntp.Status {
	return ntp.Status{Service: ntp.ServiceInfo{State: state, Source: source, OffsetMs: offsetMs}}
}

func ms(v float64) *float64 { return &v }

func (f *fx) policy(kind string, threshold *int, minutes int) {
	f.t.Helper()
	if _, err := f.mon.CreatePolicy(f.ctx, f.admin, monitoring.PolicyInput{
		OrganizationID: &f.acme, Name: "Time: " + kind, Kind: kind, Threshold: threshold, Minutes: minutes, Severity: monitoring.SeverityWarning,
	}); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fx) evaluate() {
	f.t.Helper()
	if _, err := f.mon.Evaluate(f.ctx); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fx) open(dev uuid.UUID) string {
	return f.str(`SELECT coalesce(string_agg(kind, ' | ' ORDER BY kind), '') FROM alerts WHERE device_id = $1 AND status <> 'resolved'`, dev)
}

func (f *fx) resolution(dev uuid.UUID, kind string) string {
	return f.str(`SELECT coalesce((SELECT resolution FROM alerts WHERE device_id = $1 AND kind = $2 ORDER BY seq DESC LIMIT 1), '')`, dev, kind)
}

func ten() *int { v := 10; return &v }

func TestClockDriftAlertOpensAndResolves(t *testing.T) {
	f := newFx(t)
	f.policy(ntp.KindClockDrift, ten(), 1)
	d := f.device("WIN-1", "windows")
	linux := f.device("lin-1", "linux")

	f.snapshot(d, 1, status("Running", "time.windows.com", ms(4000)))
	f.snapshot(linux, 1, status("Running", "x", ms(900000)))
	f.evaluate()
	if got := f.open(d); got != "" {
		t.Fatalf("4 s off with a limit of 10: %q", got)
	}
	f.snapshot(d, 1, status("Running", "time.windows.com", ms(-42500)))
	f.evaluate()
	if got := f.open(d); got != ntp.KindClockDrift {
		t.Fatalf("42.5 s off: %q", got)
	}
	detail := f.str(`SELECT detail FROM alerts WHERE device_id = $1 AND kind = $2`, d, ntp.KindClockDrift)
	if !strings.Contains(detail, "42.5 seconds away from its time source") {
		t.Errorf("detail %q", detail)
	}
	if got := f.str(`SELECT last_value::text FROM alerts WHERE device_id = $1`, d); got != "42.5" {
		t.Errorf("value %s", got)
	}
	// A Linux computer's drift is not a Windows module's business.
	if got := f.open(linux); got != "" {
		t.Errorf("the Linux computer: %q", got)
	}
	f.snapshot(d, 1, status("Running", "time.windows.com", ms(80)))
	f.evaluate()
	if got := f.open(d); got != "" || f.resolution(d, ntp.KindClockDrift) != "cleared" {
		t.Errorf("after the fix: %q, %q", got, f.resolution(d, ntp.KindClockDrift))
	}
	// A reading that is old is not judged.
	f.snapshot(d, 5*60, status("Running", "time.windows.com", ms(90000)))
	f.evaluate()
	if got := f.open(d); got != "" {
		t.Errorf("a stale reading raised %q", got)
	}
}

func TestNotSyncedWaitsForItsGrace(t *testing.T) {
	f := newFx(t)
	f.policy(ntp.KindNotSynced, nil, 30)
	d := f.device("WIN-1", "windows")
	f.snapshot(d, 1, status("Stopped", "", nil))
	f.evaluate()
	if got := f.open(d); got != "" {
		t.Fatalf("raised before the grace: %q", got)
	}
	// The condition has held since before the grace.
	f.exec(`UPDATE windows_module_conditions SET since = now() - interval '31 minutes'`)
	f.snapshot(d, 1, status("Stopped", "", nil))
	f.evaluate()
	if got := f.open(d); got != ntp.KindNotSynced {
		t.Fatalf("after the grace: %q", got)
	}
	if detail := f.str(`SELECT detail FROM alerts WHERE device_id = $1`, d); !strings.Contains(detail, "is stopped") || !strings.Contains(detail, "Time tab") {
		t.Errorf("detail %q", detail)
	}
	f.snapshot(d, 1, status("Running", "time.windows.com,0x9", ms(2)))
	f.evaluate()
	if got := f.open(d); got != "" || f.resolution(d, ntp.KindNotSynced) != "cleared" {
		t.Errorf("after it followed a source: %q, %q", got, f.resolution(d, ntp.KindNotSynced))
	}
}
