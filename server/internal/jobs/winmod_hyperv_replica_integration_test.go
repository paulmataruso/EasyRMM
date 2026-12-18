//go:build integration

package jobs

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	hvmod "github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv"
)

// Hyper-V Replica (wave 2, WP-R) through the real winmod path and the real catalog, against a real PostgreSQL: the organization's opt-in,
// the other host (recorded, held, locked and audited), the order of a planned failover, and who may run what.

type replicaFixture struct {
	*createFixture
	peer, primary uuid.UUID
}

func replicaFixtureNew(t *testing.T) *replicaFixture {
	t.Helper()
	c := createFixtureNew(t)
	r := &replicaFixture{createFixture: c, primary: c.dev}
	c.admin = c.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: c.acme})
	r.peer = c.winmodDevice("HV-PEER", "windows")
	c.setVersion(r.peer, hvAgent)
	// Both hosts have been read as Hyper-V hosts.
	for _, d := range []uuid.UUID{r.primary, r.peer} {
		c.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', 'hyperv.inventory', '', now(), false, $2)`,
			d, `{"total":0,"truncated":false,"vms":[]}`)
	}
	// The other host has reported its own full name (an old read: it is the name that counts, not the age).
	r.seen(r.peer, "hv-peer.corp.example", "", 2*time.Hour)
	return r
}

// seen stores a host-wide replica_status of the device, taken that long ago: the full name the host reports and the rows of its replicated VMs.
func (r *replicaFixture) seen(dev uuid.UUID, fqdn, rows string, age time.Duration) {
	r.t.Helper()
	r.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.replica_status'`, dev)
	r.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', 'hyperv.replica_status', '', now() - make_interval(secs => $2), false, $3)`,
		dev, age.Seconds(), fmt.Sprintf(`{"scope":"host","host":{"fqdn":%q,"truncated":false,"vms":[%s]},"vm":null}`, fqdn, rows))
}

// vmRow is one VM of a host-wide read: its replication and its power.
func vmRow(vm, mode, state, power string) string {
	return fmt.Sprintf(`{"id":%q,"name":"guest-1","state":%q,"mode":%q,"health":"normal","power":%q}`, vm, state, mode, power)
}

func (r *replicaFixture) allow(on bool) {
	r.t.Helper()
	r.exec(`UPDATE organizations SET hyperv_allow_unencrypted_replica = $2 WHERE id = $1`, r.acme, on)
}

func (r *replicaFixture) run(who access.Caller, dev uuid.UUID, action, params, confirm string) (*WinmodRun, error) {
	return r.svc.RunWinmod(r.ctx, who, WinmodInput{DeviceID: dev, Action: action, Params: json.RawMessage(params), Confirm: confirm})
}

func (r *replicaFixture) enable(who access.Caller, op uuid.UUID, extra string) (*WinmodRun, error) {
	p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q,"replicaServer":"hv-peer.corp.example"%s}`, op, vmA, r.peer, extra)
	return r.run(who, r.primary, "hyperv.replica_enable", p, "hyperv.replica_enable:guest-1")
}

func (r *replicaFixture) configure(who access.Caller, op uuid.UUID) (*WinmodRun, error) {
	p := fmt.Sprintf(`{"opId":%q,"device":"HV-PEER","primaryServer":"hv-host.corp.example","storagePath":"D:\\Replicas"}`, op)
	return r.run(who, r.peer, "hyperv.replica_configure_host", p, "hyperv.replica_configure_host:HV-PEER")
}

func (r *replicaFixture) planned(who access.Caller, op uuid.UUID, extra string) (*WinmodRun, error) {
	p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q%s}`, op, vmA, r.peer, extra)
	return r.run(who, r.primary, "hyperv.replica_failover_planned", p, "hyperv.replica_failover_planned:guest-1")
}

// reverse runs on the replica host: the peer is the primary.
func (r *replicaFixture) reverse(who access.Caller, op uuid.UUID, switchOver bool) (*WinmodRun, error) {
	p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q,"switchOver":%t}`, op, vmA, r.primary, switchOver)
	return r.run(who, r.peer, "hyperv.replica_reverse", p, "hyperv.replica_reverse:guest-1")
}

func conflictCode(t *testing.T, err error) string {
	t.Helper()
	e, ok := apperr.As(err)
	if !ok || e.Kind != apperr.KindConflict {
		t.Fatalf("not a conflict: %v", err)
	}
	return e.Code
}

// The setting is the server's: off, replica_configure_host and replica_enable are refused before any job or record exists, whatever the
// caller holds; on, they go through and the audit row of the record carries the warning. The other actions never read it.
func TestWinmodHyperVReplicaOptIn(t *testing.T) {
	r := replicaFixtureNew(t)
	jobs, recs := func() int { return r.count(`SELECT count(*) FROM jobs`) }, func() int { return r.count(`SELECT count(*) FROM hyperv_operations`) }
	r.allow(false)
	j0 := jobs()
	for name, f := range map[string]func() error{
		"configure": func() error { _, err := r.configure(r.admin, uuid.New()); return err },
		"enable":    func() error { _, err := r.enable(r.admin, uuid.New(), ""); return err },
	} {
		if code := conflictCode(t, f()); code != hyperv.CodeUnencryptedReplicaRefused {
			t.Errorf("%s with the setting off: %s", name, code)
		}
	}
	if jobs() != j0 || recs() != 0 {
		t.Error("a refused request left a job or a record")
	}

	r.allow(true)
	opE, opC := uuid.New(), uuid.New()
	if _, err := r.enable(r.admin, opE, ""); err != nil {
		e, _ := apperr.As(err)
		t.Fatalf("enable with the setting on: %v %v", err, e)
	}
	if _, err := r.configure(r.admin, opC); err != nil {
		t.Fatalf("configure with the setting on: %v", err)
	}
	for _, op := range []uuid.UUID{opE, opC} {
		got := r.str(`SELECT details::text FROM audit_log WHERE action = 'hyperv.operation_recorded' AND target_id = $1 ORDER BY occurred_at LIMIT 1`, op.String())
		if !strings.Contains(got, hyperv.UnencryptedReplicaWarning) {
			t.Errorf("the record's audit row does not carry the warning: %s", got)
		}
	}
	// Turned off again, the next request is refused: the setting is read every time, in the request's own transaction.
	r.allow(false)
	if code := conflictCode(t, func() error { _, err := r.enable(r.admin, uuid.New(), ""); return err }()); code != hyperv.CodeUnencryptedReplicaRefused {
		t.Errorf("after it was turned off: %s", code)
	}
	r.exec(`UPDATE hyperv_operations SET state = 'abandoned', settled_at = now() WHERE settled_at IS NULL`)
	// A planned failover, a reverse, a removal and a test do not set up replication over HTTP: the setting does not stop them from being asked.
	other := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-2","peerDeviceId":%q}`, uuid.New(), vmB, r.peer)
	if _, err := r.run(r.admin, r.primary, "hyperv.replica_failover_planned", other, "hyperv.replica_failover_planned:guest-2"); err != nil {
		t.Errorf("planned failover with the setting off: %v", err)
	}
}

// An operation with another host: the record names it as a peer, so both hosts are held and both are audited; the warning is in both rows.
func TestWinmodHyperVReplicaPeer(t *testing.T) {
	r := replicaFixtureNew(t)
	r.allow(true)
	op := uuid.New()
	run, err := r.enable(r.admin, op, `,"frequencySeconds":"300","recoveryPoints":2,"compression":true`)
	if err != nil {
		e, _ := apperr.As(err)
		t.Fatalf("%v %v", err, e)
	}
	if r.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND kind = 'replica_enable' AND device_id = $2 AND peer_device_ids = ARRAY[$3]::uuid[] AND hold AND job_id = $4`,
		op, r.primary, r.peer, run.JobID) != 1 {
		t.Error("the record does not name the other host as its peer, or does not hold")
	}
	// Both hosts are audited, the warning and the peer's name in the rows.
	for _, d := range []uuid.UUID{r.primary, r.peer} {
		if r.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.operation_recorded' AND target_id = $1 AND device_id = $2 AND details::text LIKE '%'||$3||'%'`,
			op.String(), d, "not encrypted") != 1 {
			t.Errorf("no audit row, or none with the warning, for host %s", d)
		}
	}
	// Both hosts are held (the patching agent's restarts wait on both).
	held, err := r.hv.HeldDevices(r.ctx, []uuid.UUID{r.primary, r.peer})
	if err != nil || !held[r.primary] || !held[r.peer] {
		t.Errorf("held %v, %v", held, err)
	}
	// The detail keeps nothing a later request needs for an enable; the operation is open on the peer too, so nothing else starts there.
	if _, err := r.run(r.admin, r.peer, "hyperv.replica_remove", fmt.Sprintf(`{"vmId":%q,"vmName":"guest-1"}`, vmA), "hyperv.replica_remove:guest-1"); err != nil {
		t.Errorf("a plain action is not an operation: %v", err)
	}
	if code := conflictCode(t, func() error {
		p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q}`, uuid.New(), vmA, r.primary)
		_, err := r.run(r.admin, r.peer, "hyperv.replica_failover_planned", p, "hyperv.replica_failover_planned:guest-1")
		return err
	}()); code != "vm_operation_open" {
		t.Errorf("an operation on a VM that the other host has open: %s", code)
	}
	if code := conflictCode(t, func() error { _, err := r.planned(r.admin, uuid.New(), ""); return err }()); code != "vm_operation_open" {
		t.Errorf("a second operation on the VM: %s", code)
	}
}

func TestWinmodHyperVReplicaPeerRefusals(t *testing.T) {
	r := replicaFixtureNew(t)
	r.allow(true)
	jobs := func() int { return r.count(`SELECT count(*) FROM jobs`) }
	j0 := jobs()
	ask := func(peer, server string) error {
		p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q,"replicaServer":%q}`, uuid.New(), vmA, peer, server)
		_, err := r.run(r.admin, r.primary, "hyperv.replica_enable", p, "hyperv.replica_enable:guest-1")
		return err
	}
	// The other host is this host.
	if e, _ := apperr.As(ask(r.primary.String(), "hv-host")); e == nil || e.Kind != apperr.KindInvalid {
		t.Errorf("itself as the other host: %v", e)
	}
	// A computer that is nobody's: another organization, or not at all.
	if e, _ := apperr.As(ask(uuid.NewString(), "hv-peer")); e == nil || e.Kind != apperr.KindInvalid {
		t.Errorf("an unknown computer: %v", e)
	}
	otherOrg := r.id(`INSERT INTO organizations (name) VALUES ('Other') RETURNING id`)
	otherSite := r.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Far') RETURNING id`, otherOrg)
	foreign := r.device(otherSite, "HV-FOREIGN", "windows")
	if e, _ := apperr.As(ask(foreign.String(), "hv-foreign")); e == nil || e.Kind != apperr.KindInvalid {
		t.Errorf("a computer of another organization: %v", e)
	}
	// The replica server is not the other host.
	if code := conflictCode(t, ask(r.peer.String(), "somewhere-else.corp.example")); code != "replica_server_mismatch" {
		t.Errorf("a server that is not the other host: %s", code)
	}
	// The other host has not been read as a Hyper-V host, is silent, or is too old.
	r.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1`, r.peer)
	if code := conflictCode(t, ask(r.peer.String(), "hv-peer")); code != "peer_not_hyperv" {
		t.Errorf("not a Hyper-V host: %s", code)
	}
	r.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', 'hyperv.inventory', '', now(), false, '{"total":0,"truncated":false,"vms":[]}')`, r.peer)
	r.exec(`UPDATE devices SET agent_last_seen_at = now() - interval '1 hour' WHERE id = $1`, r.peer)
	if code := conflictCode(t, ask(r.peer.String(), "hv-peer")); code != "peer_offline" {
		t.Errorf("a silent host: %s", code)
	}
	r.exec(`UPDATE devices SET agent_last_seen_at = now(), agent_version = '1.0.0-rc.1' WHERE id = $1`, r.peer)
	if code := conflictCode(t, ask(r.peer.String(), "hv-peer")); code != "agent_too_old" {
		t.Errorf("an old agent: %s", code)
	}
	if jobs() != j0 || r.count(`SELECT count(*) FROM hyperv_operations`) != 0 {
		t.Error("a refused request left a job or a record")
	}
	// Anything wrong with the request is refused whatever the opt-in says.
	r.allow(false)
	if e, _ := apperr.As(ask(r.primary.String(), "hv-host")); e == nil {
		t.Error("accepted")
	}
}

// A planned failover is two operations, one on each host. The second is allowed only after the first has succeeded AND the primary really is
// prepared and off; the first is canceled whenever the primary really is prepared and the replica host has not switched over.
func TestWinmodHyperVReplicaFailoverOrder(t *testing.T) {
	r := replicaFixtureNew(t)
	// Nothing was prepared: switching over is refused.
	if code := conflictCode(t, func() error { _, err := r.reverse(r.admin, uuid.New(), true); return err }()); code != hyperv.CodeFailoverNotPrepared {
		t.Errorf("switch over without a preparation: %s", code)
	}
	// Reversing a replication that has failed over already is the host's to judge (its real state), not the record's.
	if _, err := r.reverse(r.admin, uuid.New(), false); err != nil {
		t.Errorf("a reverse without a switch-over: %v", err)
	}
	r.exec(`UPDATE hyperv_operations SET state = 'abandoned', settled_at = now()`)

	// The preparation is started on the primary: while it is open the second part is refused (and the open operation blocks it).
	prep := uuid.New()
	if _, err := r.planned(r.admin, prep, `,"mode":"prepare"`); err != nil {
		t.Fatal(err)
	}
	if got := r.str(`SELECT detail->>'mode' FROM hyperv_operations WHERE id = $1`, prep); got != "prepare" {
		t.Errorf("the record's mode %q", got)
	}
	if code := conflictCode(t, func() error { _, err := r.reverse(r.admin, uuid.New(), true); return err }()); code != "vm_operation_open" {
		t.Errorf("switch over while the preparation is open: %s", code)
	}
	// It ended well, but the primary has not been read: a failover is never started on a record alone.
	r.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now() WHERE id = $1`, prep)
	if code := conflictCode(t, func() error { _, err := r.reverse(r.admin, uuid.New(), true); return err }()); code != hyperv.CodeReplicaStateUnknown {
		t.Errorf("switch over with no read of the primary: %s", code)
	}
	// A fresh read of the primary, taken just before the switch (as the Replication view forces at confirm time): the F1 gate rests on a reading
	// newer than the preparation, not on the preparation record, so a read older than the just-settled prepare op is refused as too old.
	r.seen(r.primary, "hv-host.corp.example", vmRow(vmA, "primary", "prepared_for_failover", "off"), 0)
	sw := uuid.New()
	if _, err := r.reverse(r.admin, sw, true); err != nil {
		e, _ := apperr.As(err)
		t.Fatalf("switch over after the preparation: %v %v", err, e)
	}
	if r.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND kind = 'replica_reverse' AND device_id = $2 AND peer_device_ids = ARRAY[$3]::uuid[] AND detail->>'switchOver' = 'true'`,
		sw, r.peer, r.primary) != 1 {
		t.Error("the switch-over's record")
	}
	// The failover started on the other host: it cannot be canceled from the primary while it is open, nor once it is done.
	if code := conflictCode(t, func() error { _, err := r.planned(r.admin, uuid.New(), `,"mode":"cancel"`); return err }()); code != "vm_operation_open" {
		t.Errorf("cancel while the switch-over is open: %s", code)
	}
	r.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now() WHERE id = $1`, sw)
	if code := conflictCode(t, func() error { _, err := r.planned(r.admin, uuid.New(), `,"mode":"cancel"`); return err }()); code != hyperv.CodeFailoverSwitched {
		t.Errorf("cancel after the switch-over: %s", code)
	}
	// A switch-over cannot be repeated on the strength of the same preparation.
	if code := conflictCode(t, func() error { _, err := r.reverse(r.admin, uuid.New(), true); return err }()); code != hyperv.CodeFailoverNotPrepared {
		t.Errorf("a second switch-over: %s", code)
	}

	// A switch-over that was rolled back before it switched leaves the preparation in force: the primary can still be canceled.
	r2 := replicaFixtureNew(t)
	p2, s2 := uuid.New(), uuid.New()
	if _, err := r2.planned(r2.admin, p2, ""); err != nil {
		t.Fatal(err)
	}
	r2.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now() WHERE id = $1`, p2)
	r2.seen(r2.primary, "hv-host.corp.example", vmRow(vmA, "primary", "prepared_for_failover", "off"), 0)
	if _, err := r2.reverse(r2.admin, s2, true); err != nil {
		t.Fatal(err)
	}
	r2.exec(`UPDATE hyperv_operations SET state = 'rolled_back', settled_at = now() WHERE id = $1`, s2)
	if _, err := r2.planned(r2.admin, uuid.New(), `,"mode":"cancel"`); err != nil {
		e, _ := apperr.As(err)
		t.Errorf("cancel after a switch-over that was rolled back: %v %v", err, e)
	}
}

// Who may run what: tier 3 asks for the typed confirmation and a step-up and the permission of FOUNDATION section 4; a Technician (operate)
// holds none of them. The plain actions never create a record.
func TestWinmodHyperVReplicaWhoAndConfirm(t *testing.T) {
	r := replicaFixtureNew(t)
	r.allow(true)
	jobs := func() int { return r.count(`SELECT count(*) FROM jobs`) }
	j0 := jobs()
	if _, err := r.enable(r.tech, uuid.New(), ""); err == nil {
		t.Error("a Technician enabled replication")
	}
	if _, err := r.run(r.tech, r.primary, "hyperv.replica_remove", fmt.Sprintf(`{"vmId":%q,"vmName":"guest-1"}`, vmA), "hyperv.replica_remove:guest-1"); err == nil {
		t.Error("a Technician removed a replication")
	}
	// A wrong confirmation, or none.
	for _, confirm := range []string{"", "hyperv.replica_remove:other", "hyperv.replica_enable:guest-1"} {
		if _, err := r.run(r.admin, r.primary, "hyperv.replica_remove", fmt.Sprintf(`{"vmId":%q,"vmName":"guest-1"}`, vmA), confirm); err == nil {
			t.Errorf("a removal with the confirmation %q", confirm)
		}
	}
	// No step-up: nothing is queued, and an operation leaves no record.
	r.svc.SetStepUp(stepUpStub{err: fmt.Errorf("too old")})
	if _, err := r.enable(r.admin, uuid.New(), ""); err == nil {
		t.Error("enable without a step-up")
	}
	if _, err := r.run(r.admin, r.primary, "hyperv.replica_failover_test", fmt.Sprintf(`{"vmId":%q,"vmName":"guest-1","mode":"start"}`, vmA), "hyperv.replica_failover_test:guest-1"); err == nil {
		t.Error("a test failover without a step-up")
	}
	r.svc.SetStepUp(stepUpStub{})
	if jobs() != j0 || r.count(`SELECT count(*) FROM hyperv_operations`) != 0 {
		t.Error("a refused request left a job or a record")
	}
	// The plain actions queue a job and make no record of an operation; the read needs only to be seen.
	for action, params := range map[string]string{
		"hyperv.replica_remove":        fmt.Sprintf(`{"vmId":%q,"vmName":"guest-1"}`, vmA),
		"hyperv.replica_failover_test": fmt.Sprintf(`{"vmId":%q,"vmName":"guest-1","mode":"stop"}`, vmA),
	} {
		if _, err := r.run(r.admin, r.primary, action, params, action+":guest-1"); err != nil {
			t.Errorf("%s: %v", action, err)
		}
	}
	if _, err := r.run(r.tech, r.primary, "hyperv.replica_status", `{}`, ""); err != nil {
		t.Errorf("the read: %v", err)
	}
	if r.count(`SELECT count(*) FROM hyperv_operations`) != 0 {
		t.Error("a plain action made a record")
	}
	// The permission of each action is the table's.
	cat, _ := winmod.NewCatalog(hvmod.Actions()...)
	for name, perm := range map[string]rbac.Permission{
		"hyperv.replica_configure_host": rbac.PermHyperVManage, "hyperv.replica_enable": rbac.PermHyperVManage, "hyperv.replica_status": rbac.PermHyperVView,
		"hyperv.replica_failover_test": rbac.PermHyperVManage, "hyperv.replica_failover_planned": rbac.PermHyperVDestroy, "hyperv.replica_reverse": rbac.PermHyperVDestroy,
		"hyperv.replica_remove": rbac.PermHyperVDestroy,
	} {
		if a, ok := cat.Lookup(name); !ok || a.Permission != perm {
			t.Errorf("%s: %v", name, a.Permission)
		}
	}
}
