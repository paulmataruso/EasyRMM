//go:build integration

package host_test

import (
	"context"
	"crypto/rand"
	"fmt"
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
	"github.com/paulmataruso/easyrmm/server/internal/modsnap"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv"
)

// The module's alerts, from the stored health and status, through the real monitoring evaluator, module gate and role-removal hook,
// on real PostgreSQL (ADR-0099 section 9). Snapshots are put in as the winmod result path writes them.

type fx struct {
	t     *testing.T
	ctx   context.Context
	db    *database.DB
	mods  *modules.Service
	mon   *monitoring.Service
	acme  uuid.UUID
	hq    uuid.UUID
	admin access.Caller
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
	// The module's whole registration, as the application does it: hyperv.AlertKinds returns the host package's.
	if err := monitoring.RegisterModuleAlerts(hyperv.AlertKinds()); err != nil {
		t.Fatal(err)
	}
	f.mods.OnRoleRemoved(modsnap.OnRoleRemoved)
	f.mods.OnRoleRemoved(monitoring.RoleRemovedHook)
	f.mods.OnEnabled(monitoring.EnsureDefaults)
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

// device enrolls a Windows device with the Hyper-V role present.
func (f *fx) device(name string) uuid.UUID {
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at, roles, roles_at)
		VALUES ($1, $2, $3, $3, 'windows', $4, now() - interval '1 day', now(), '[{"name":"hyperv","state":"present"}]', now()) RETURNING id`,
		f.acme, f.hq, name, key)
}

// put stores a result of an action, taken ago minutes ago.
func (f *fx) put(dev uuid.UUID, action string, ago int, data string) {
	f.t.Helper()
	f.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, data)
		VALUES ($1, 'hyperv', $2, '', now() - make_interval(mins => $3), $4::jsonb)
		ON CONFLICT (device_id, action, params_hash) DO UPDATE SET taken_at = excluded.taken_at, data = excluded.data`, dev, action, ago, data)
}

func (f *fx) status(dev uuid.UUID, state string) {
	f.put(dev, "hyperv.status", 0, `{"serviceState":"`+state+`"}`)
}

func (f *fx) evaluate() {
	f.t.Helper()
	if _, err := f.mon.Evaluate(f.ctx); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fx) open(dev uuid.UUID) string {
	return f.str(`SELECT coalesce(string_agg(name, ' | ' ORDER BY name), '') FROM alerts WHERE device_id = $1 AND status <> 'resolved'`, dev)
}

func (f *fx) resolution(dev uuid.UUID, kind string) string {
	return f.str(`SELECT coalesce((SELECT resolution FROM alerts WHERE device_id = $1 AND kind = $2 ORDER BY seq DESC LIMIT 1), '')`, dev, kind)
}

func (f *fx) count(sql string, args ...any) int {
	f.t.Helper()
	var n int
	_, _ = fmt.Sscan(f.str(`SELECT (`+sql+`)::text`, args...), &n)
	return n
}

func grp(vms ...string) string {
	items := make([]string, len(vms))
	for i, n := range vms {
		items[i] = `{"id":"` + n + `","name":"` + n + `","state":"s"}`
	}
	return fmt.Sprintf(`{"count":%d,"vms":[%s]}`, len(vms), strings.Join(items, ","))
}

// healthJSON is a health with each group filled as asked.
func healthJSON(critical, lost, repl, auto, ckpt string, replApplies bool) string {
	return fmt.Sprintf(`{"serviceState":"running","vmCount":3,"critical":%s,"heartbeatLost":%s,"replicationApplies":%t,"replicationCritical":%s,"autoStartOff":%s,"checkpoints":%s,"truncated":false}`,
		critical, lost, replApplies, repl, auto, ckpt)
}

var none = grp()

const (
	stopped = "Hyper-V: service stopped"
	crit    = "Hyper-V: virtual machine in a critical state"
	hb      = "Hyper-V: virtual machine lost its heartbeat"
	old     = "Hyper-V: checkpoint kept too long"
	repl    = "Hyper-V: replication unhealthy"
	auto    = "Hyper-V: virtual machine set to start is off"
)

func TestDefaultPoliciesAreCreatedOnceAndOneStartsOff(t *testing.T) {
	f := newFx(t)
	f.device("hv1")
	f.evaluate()
	f.evaluate()
	if n := f.count(`SELECT count(*) FROM alert_policies WHERE organization_id = $1 AND module = 'hyperv'`, f.acme); n != 6 {
		t.Errorf("%d default policies, want 6", n)
	}
	if got := f.str(`SELECT string_agg(default_key, ',' ORDER BY default_key) FROM alert_policies WHERE module = 'hyperv' AND NOT enabled`); got != "autostart_vm_off" {
		t.Errorf("policies that start off: %q", got)
	}
	if got := f.str(`SELECT minutes::text FROM alert_policies WHERE default_key = 'service_stopped'`); got != "10" {
		t.Errorf("the service grace is %s minutes", got)
	}
	if got := f.str(`SELECT threshold::text FROM alert_policies WHERE default_key = 'checkpoint_old'`); got != "7" {
		t.Errorf("the checkpoint default is %s days", got)
	}
	// Off and on again creates nothing twice.
	for _, on := range []bool{false, true} {
		if err := f.mods.SetEnabled(f.ctx, f.admin, modules.AtOrganization, f.acme, modules.HyperV, on); err != nil {
			t.Fatal(err)
		}
	}
	if n := f.count(`SELECT count(*) FROM alert_policies WHERE organization_id = $1 AND module = 'hyperv'`, f.acme); n != 6 {
		t.Errorf("%d default policies after off and on, want 6", n)
	}
}

func TestEachKindOpensAndClears(t *testing.T) {
	f := newFx(t)
	dev := f.device("hv1")
	f.evaluate()
	f.status(dev, "running")
	f.put(dev, "hyperv.health", 0, healthJSON(grp("web1"), none, none, none, `{"total":0,"items":[]}`, false))
	f.evaluate()
	if got := f.open(dev); got != crit {
		t.Fatalf("a critical VM: open %q", got)
	}
	if sev := f.str(`SELECT severity FROM alerts WHERE name = $1`, crit); sev != "critical" {
		t.Errorf("severity %s", sev)
	}
	f.put(dev, "hyperv.health", 0, healthJSON(none, none, none, none, `{"total":0,"items":[]}`, false))
	f.evaluate()
	if got := f.open(dev); got != "" || f.resolution(dev, "hyperv_vm_critical") != "cleared" {
		t.Errorf("after: open %q, resolution %q", got, f.resolution(dev, "hyperv_vm_critical"))
	}

	// Replication: only on a host that replicates.
	f.put(dev, "hyperv.health", 0, healthJSON(none, none, grp("db1"), none, `{"total":0,"items":[]}`, true))
	f.evaluate()
	if got := f.open(dev); got != repl {
		t.Fatalf("replication: open %q", got)
	}
	f.put(dev, "hyperv.health", 0, healthJSON(none, none, none, none, `{"total":0,"items":[]}`, false))
	f.evaluate()
	if got := f.open(dev); got != "" || f.resolution(dev, "hyperv_replication_unhealthy") != "not_applicable" {
		t.Errorf("no replication: open %q, resolution %q", got, f.resolution(dev, "hyperv_replication_unhealthy"))
	}

	// An old checkpoint: seven days by default, from the age the host read.
	ck := `{"total":1,"items":[{"vmId":"a","vmName":"web1","type":"standard","created":"x","ageSeconds":%d}]}`
	f.put(dev, "hyperv.health", 0, healthJSON(none, none, none, none, fmt.Sprintf(ck, 6*86400), false))
	f.evaluate()
	if got := f.open(dev); got != "" {
		t.Fatalf("a six day old checkpoint: open %q", got)
	}
	f.put(dev, "hyperv.health", 0, healthJSON(none, none, none, none, fmt.Sprintf(ck, 8*86400), false))
	f.evaluate()
	if got := f.open(dev); got != old {
		t.Fatalf("an eight day old checkpoint: open %q", got)
	}
	// A policy of 14 days judges the same reading as fine, and the alert clears.
	f.exec(`UPDATE alert_policies SET threshold = 14 WHERE default_key = 'checkpoint_old'`)
	f.evaluate()
	if got := f.open(dev); got != "" {
		t.Errorf("a 14 day policy: open %q", got)
	}
}

func TestGraceKindsWaitAndAutostartStartsOff(t *testing.T) {
	f := newFx(t)
	dev := f.device("hv1")
	f.evaluate()
	f.status(dev, "running")
	f.put(dev, "hyperv.health", 0, healthJSON(none, grp("web1"), none, grp("web2"), `{"total":0,"items":[]}`, false))
	f.evaluate()
	// The heartbeat waits out its 60 minutes; the autostart policy is off.
	if got := f.open(dev); got != "" {
		t.Fatalf("before the grace: open %q", got)
	}
	f.exec(`UPDATE windows_module_conditions SET since = now() - interval '2 hours'`)
	f.put(dev, "hyperv.health", 0, healthJSON(none, grp("web1"), none, grp("web2"), `{"total":0,"items":[]}`, false))
	f.evaluate()
	if got := f.open(dev); got != hb {
		t.Fatalf("after the grace: open %q", got)
	}
	// Turn the autostart policy on: it opens after its own grace.
	f.exec(`UPDATE alert_policies SET enabled = true WHERE default_key = 'autostart_vm_off'`)
	f.evaluate()
	f.exec(`UPDATE windows_module_conditions SET since = now() - interval '2 hours'`)
	f.put(dev, "hyperv.health", 0, healthJSON(none, grp("web1"), none, grp("web2"), `{"total":0,"items":[]}`, false))
	f.evaluate()
	if got := f.open(dev); got != auto+" | "+hb && got != hb+" | "+auto {
		t.Errorf("both: open %q", got)
	}
}

func TestServiceStoppedWaitsTenMinutesAndClears(t *testing.T) {
	f := newFx(t)
	dev := f.device("hv1")
	f.evaluate()
	f.status(dev, "stopped")
	f.evaluate()
	if got := f.open(dev); got != "" {
		t.Fatalf("the grace has not passed: open %q", got)
	}
	f.exec(`UPDATE windows_module_conditions SET since = now() - interval '15 minutes'`)
	f.status(dev, "stopped")
	f.evaluate()
	if got := f.open(dev); got != stopped {
		t.Fatalf("after ten minutes: open %q", got)
	}
	if sev := f.str(`SELECT severity FROM alerts WHERE name = $1`, stopped); sev != "critical" {
		t.Errorf("severity %s", sev)
	}
	f.status(dev, "running")
	f.evaluate()
	if got := f.open(dev); got != "" || f.resolution(dev, "hyperv_service_stopped") != "cleared" {
		t.Errorf("running again: open %q, resolution %q", got, f.resolution(dev, "hyperv_service_stopped"))
	}
}

// A health that is old, or that says nothing (the service is not running), is "unknown", never "holds" and never "clear": an open
// alert stays as it is.
func TestAStaleOrEmptyHealthIsUnknown(t *testing.T) {
	f := newFx(t)
	dev := f.device("hv1")
	f.evaluate()
	f.status(dev, "running")
	f.put(dev, "hyperv.health", 0, healthJSON(grp("web1"), none, none, none, `{"total":0,"items":[]}`, false))
	f.evaluate()
	if got := f.open(dev); got != crit {
		t.Fatalf("open %q", got)
	}
	// Four hours old: older than the age a snapshot may be judged at; the alert neither opens again nor clears.
	f.put(dev, "hyperv.health", 4*60, healthJSON(none, none, none, none, `{"total":0,"items":[]}`, false))
	f.evaluate()
	if got := f.open(dev); got != crit {
		t.Errorf("a stale health cleared the alert: open %q", got)
	}
	// The service is not running: the health cannot tell about the VMs either.
	f.put(dev, "hyperv.health", 0, `{"serviceState":"stopped","vmCount":0}`)
	f.evaluate()
	if got := f.open(dev); got != crit {
		t.Errorf("a health read with the service stopped cleared the alert: open %q", got)
	}
	// And a stale reading opens nothing.
	other := f.device("hv2")
	f.put(other, "hyperv.health", 4*60, healthJSON(grp("web9"), none, none, none, `{"total":0,"items":[]}`, false))
	f.evaluate()
	if got := f.open(other); got != "" {
		t.Errorf("a stale health opened %q", got)
	}
}

// A lifecycle change drops only the VM reads; the alerts keep reading the health, status and inventory they were given.
func TestAlertsKeepTheirSnapshotsAfterALifecycleChange(t *testing.T) {
	f := newFx(t)
	dev := f.device("hv1")
	for _, a := range []string{"hyperv.status", "hyperv.health", "hyperv.inventory"} {
		f.put(dev, a, 0, `{}`)
	}
	for _, a := range hyperv.Actions() {
		if !a.Changes || a.Name == "hyperv.service_restart" {
			continue
		}
		for _, kept := range []string{"hyperv.health", "hyperv.inventory"} {
			for _, dropped := range a.Invalidates {
				if dropped == kept {
					t.Errorf("%s drops %s, which the alerts read", a.Name, kept)
				}
			}
		}
	}
}

func TestAModuleThatIsOffRaisesNothing(t *testing.T) {
	f := newFx(t)
	dev := f.device("hv1")
	f.evaluate()
	f.status(dev, "running")
	f.put(dev, "hyperv.health", 0, healthJSON(grp("web1"), none, none, none, `{"total":0,"items":[]}`, false))
	f.evaluate()
	if got := f.open(dev); got != crit {
		t.Fatalf("open %q", got)
	}
	if err := f.mods.SetEnabled(f.ctx, f.admin, modules.AtOrganization, f.acme, modules.HyperV, false); err != nil {
		t.Fatal(err)
	}
	f.evaluate()
	if got := f.open(dev); got != "" || f.resolution(dev, "hyperv_vm_critical") != "module_off" {
		t.Errorf("module off: open %q, resolution %q", got, f.resolution(dev, "hyperv_vm_critical"))
	}
}
