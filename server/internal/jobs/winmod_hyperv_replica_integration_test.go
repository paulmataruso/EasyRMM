//go:build integration

package jobs

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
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
	// The F1 switch-over prelude polls for the server's read of the primary; keep the budget short for tests (a real agent settles in ms here).
	switchOverReadBudget, switchOverPollInterval = 2*time.Second, 10*time.Millisecond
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
	// The VM has no TPM, as its fresh TPM read says, so Replica's destination check (ADR-0115 section 8.3) lets it go anywhere.
	for _, vm := range []string{vmA, vmB} {
		r.snapshot(r.primary, "hyperv.vm_tpm_status", fmt.Sprintf(`{"vmId":%q}`, vm), strings.Replace(tpmStatus(false, false), vmA, vm, 1), 0)
	}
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

func (r *replicaFixture) unconfigure(who access.Caller, op uuid.UUID) (*WinmodRun, error) {
	p := fmt.Sprintf(`{"opId":%q,"device":"HV-PEER"}`, op)
	return r.run(who, r.peer, "hyperv.replica_unconfigure_host", p, "hyperv.replica_unconfigure_host:HV-PEER")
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

// withPrimaryRead settles the F1 prelude's server-dispatched host-wide replica_status read of the primary (ADR-0117), as a real agent would
// while the switch-over call blocks in the prelude, so the switch-over can proceed. rows is the primary's VM rows (vmRow(...)); body runs the
// switch-over. It is how a reachable primary is simulated: the read lands in the host-wide snapshot the gate then judges.
func (r *replicaFixture) withPrimaryRead(rows string, body func()) {
	r.t.Helper()
	// Only settle the read this body dispatches: a prior switch-over whose read timed out leaves an older queued read of the same host, and
	// settling that one would leave the real prelude read unanswered. Everything created before now() is ignored.
	var since time.Time
	if err := r.db.ReadTx(r.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(r.ctx, `SELECT now()`).Scan(&since)
	}); err != nil {
		r.t.Fatalf("read the cursor for the primary's read: %v", err)
	}
	errc := make(chan error, 1)
	go func() {
		run, err := r.awaitQueuedRead(r.primary, since)
		if err != nil {
			errc <- err
			return
		}
		if _, err := r.svc.Start(r.ctx, r.primary, run); err != nil {
			errc <- err
			return
		}
		data := fmt.Sprintf(`{"scope":"host","host":{"fqdn":"hv-host.corp.example","truncated":false,"vms":[%s]},"vm":null}`, rows)
		stdout := "EASYRMM-WINMOD-RESULT-V1 " + fmt.Sprintf(`{"ok":true,"version":1,"data":%s,"error":null}`, data) + "\n"
		errc <- r.svc.Result(r.ctx, r.primary, run, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: stdout})
	}()
	body()
	if err := <-errc; err != nil {
		r.t.Fatalf("settle the primary's read: %v", err)
	}
}

// switchOver runs a switch-over (reverse with switchOver) and settles the F1 prelude's own server read of the primary (ADR-0117) with
// primaryRows, so the switch-over's preflight judges that state. It is r.reverse(.,.,true) with the primary's read served; a switch-over whose
// authorization or read is meant to fail (so no read settles) calls r.reverse directly instead.
func (r *replicaFixture) switchOver(who access.Caller, op uuid.UUID, primaryRows string) (*WinmodRun, error) {
	r.t.Helper()
	var run *WinmodRun
	var err error
	r.withPrimaryRead(primaryRows, func() { run, err = r.reverse(who, op, true) })
	return run, err
}

// awaitQueuedRead waits for the prelude to dispatch its host-wide replica_status read of the device after the cursor and returns its run; reads
// queued before the cursor (a prior switch-over's read that timed out) are ignored.
func (r *replicaFixture) awaitQueuedRead(dev uuid.UUID, since time.Time) (uuid.UUID, error) {
	deadline := time.Now().Add(5 * time.Second)
	for {
		var run uuid.UUID
		err := r.db.ReadTx(r.ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(r.ctx, `SELECT r.id FROM job_runs r JOIN jobs j ON j.id = r.job_id
				WHERE j.kind = 'winmod' AND r.device_id = $1 AND r.status IN ('queued', 'sent') AND j.winmod->>'action' = 'hyperv.replica_status'
				  AND r.created_at > $2
				ORDER BY r.created_at DESC LIMIT 1`, dev, since).Scan(&run)
		})
		if err == nil {
			return run, nil
		}
		if !errors.Is(err, pgx.ErrNoRows) {
			return uuid.Nil, err
		}
		if time.Now().After(deadline) {
			return uuid.Nil, fmt.Errorf("the prelude did not dispatch a replica_status read of %s", dev)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func conflictCode(t *testing.T, err error) string {
	t.Helper()
	e, ok := apperr.As(err)
	if !ok || e.Kind != apperr.KindConflict {
		t.Fatalf("not a conflict: %v", err)
	}
	return e.Code
}

// Stopping a host receiving replicas is an operation that needs no opt-in (it only takes away), and while it is open no replication is started
// towards that host.
func TestWinmodHyperVReplicaStopReceiving(t *testing.T) {
	r := replicaFixtureNew(t)
	r.allow(false)
	op := uuid.New()
	if _, err := r.unconfigure(r.admin, op); err != nil {
		t.Fatalf("stop receiving: %v", err)
	}
	if n := r.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND kind = 'replica_unconfigure' AND device_id = $2`, op, r.peer); n != 1 {
		t.Fatalf("%d records", n)
	}
	r.allow(true)
	_, err := r.enable(r.admin, uuid.New(), "")
	if code := conflictCode(t, err); code != "vm_operation_open" {
		t.Errorf("enable towards a host that is stopping: %s", code)
	}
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
	prepared := vmRow(vmA, "primary", "prepared_for_failover", "off")
	// Nothing was prepared: once the server has confirmed the (reachable) primary, there is no preparation to switch over.
	r.withPrimaryRead(prepared, func() {
		if code := conflictCode(t, func() error { _, err := r.reverse(r.admin, uuid.New(), true); return err }()); code != hyperv.CodeFailoverNotPrepared {
			t.Errorf("switch over without a preparation: %s", code)
		}
	})
	// Reversing a replication that has failed over already is the host's to judge (its real state), not the record's. A reverse without a
	// switch-over takes no prelude.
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
	r.withPrimaryRead(prepared, func() {
		if code := conflictCode(t, func() error { _, err := r.reverse(r.admin, uuid.New(), true); return err }()); code != "vm_operation_open" {
			t.Errorf("switch over while the preparation is open: %s", code)
		}
	})
	r.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now() WHERE id = $1`, prep)

	// The server's fresh read shows the primary prepared and off: the switch-over goes through, and the read targeted the primary (not a
	// client-provided snapshot). The F1 gate rests on the server's own reading, taken as part of this operation, newer than the preparation.
	sw := uuid.New()
	r.withPrimaryRead(prepared, func() {
		if _, err := r.reverse(r.admin, sw, true); err != nil {
			e, _ := apperr.As(err)
			t.Fatalf("switch over after the preparation: %v %v", err, e)
		}
	})
	if r.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND kind = 'replica_reverse' AND device_id = $2 AND peer_device_ids = ARRAY[$3]::uuid[] AND detail->>'switchOver' = 'true'`,
		sw, r.peer, r.primary) != 1 {
		t.Error("the switch-over's record")
	}
	if r.count(`SELECT count(*) FROM job_runs r JOIN jobs j ON j.id = r.job_id WHERE j.kind = 'winmod' AND r.device_id = $1 AND j.winmod->>'action' = 'hyperv.replica_status'`, r.primary) == 0 {
		t.Error("the server did not read the primary before the switch-over")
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
	r.withPrimaryRead(prepared, func() {
		if code := conflictCode(t, func() error { _, err := r.reverse(r.admin, uuid.New(), true); return err }()); code != hyperv.CodeFailoverNotPrepared {
			t.Errorf("a second switch-over: %s", code)
		}
	})

	// A switch-over that was rolled back before it switched leaves the preparation in force: the primary can still be canceled.
	r2 := replicaFixtureNew(t)
	p2, s2 := uuid.New(), uuid.New()
	if _, err := r2.planned(r2.admin, p2, ""); err != nil {
		t.Fatal(err)
	}
	r2.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now() WHERE id = $1`, p2)
	r2.withPrimaryRead(vmRow(vmA, "primary", "prepared_for_failover", "off"), func() {
		if _, err := r2.reverse(r2.admin, s2, true); err != nil {
			t.Fatal(err)
		}
	})
	r2.exec(`UPDATE hyperv_operations SET state = 'rolled_back', settled_at = now() WHERE id = $1`, s2)
	if _, err := r2.planned(r2.admin, uuid.New(), `,"mode":"cancel"`); err != nil {
		e, _ := apperr.As(err)
		t.Errorf("cancel after a switch-over that was rolled back: %v %v", err, e)
	}
}

// F1 (ADR-0117): the switch-over rests on the server's OWN fresh read of the primary, taken as part of the operation, not on a client-provided
// snapshot. If the server cannot confirm the primary (unreachable, read never settles) the switch-over is refused and no failover job is made;
// if the server's read shows the primary is no longer prepared (canceled out of band), the switch-over is refused on the live reading.
func TestWinmodHyperVReplicaSwitchOverPrimaryRead(t *testing.T) {
	// The primary cannot be confirmed: nothing settles the server's read, so after the budget it is refused, and no failover record is made.
	r := replicaFixtureNew(t)
	prep := uuid.New()
	if _, err := r.planned(r.admin, prep, `,"mode":"prepare"`); err != nil {
		t.Fatal(err)
	}
	r.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now() WHERE id = $1`, prep)
	switchOverReadBudget = 150 * time.Millisecond
	if code := conflictCode(t, func() error { _, err := r.reverse(r.admin, uuid.New(), true); return err }()); code != "replica_primary_unconfirmed" {
		t.Errorf("switch over when the primary cannot be confirmed: %s", code)
	}
	if n := r.count(`SELECT count(*) FROM hyperv_operations WHERE kind = 'replica_reverse'`); n != 0 {
		t.Errorf("an unconfirmed switch-over left %d failover records", n)
	}
	switchOverReadBudget = 2 * time.Second

	// A reachable primary whose live reading shows it is no longer prepared (e.g. canceled outside EasyRMM since the preparation): the switch-over
	// is refused on the server's own reading, so a stale copy is never raised while the primary runs.
	r2 := replicaFixtureNew(t)
	p2 := uuid.New()
	if _, err := r2.planned(r2.admin, p2, `,"mode":"prepare"`); err != nil {
		t.Fatal(err)
	}
	r2.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now() WHERE id = $1`, p2)
	r2.withPrimaryRead(vmRow(vmA, "primary", "replicating", "running"), func() {
		if code := conflictCode(t, func() error { _, err := r2.reverse(r2.admin, uuid.New(), true); return err }()); code != hyperv.CodeFailoverNotPrepared {
			t.Errorf("switch over when the server's read shows the primary is not prepared: %s", code)
		}
	})
	if n := r2.count(`SELECT count(*) FROM hyperv_operations WHERE kind = 'replica_reverse'`); n != 0 {
		t.Errorf("a refused switch-over left %d failover records", n)
	}
}

// F6 (ADR-0117): a break-glass forced cancel recovers a prepared primary when the partner host is down, with the typed risk acknowledgement
// "SPLIT-BRAIN <vmName>" in the request's acks. It overrides only the can't-confirm refusal; it never forces past positive evidence the partner
// switched over, nor past the F2 peer-identity check. The forced cancel is audited.
func TestWinmodHyperVReplicaForceCancel(t *testing.T) {
	r := replicaFixtureNew(t)
	// A preparation succeeded on the primary; the partner (replica host) has not been read (it is down), and there is a record of the
	// relationship (the reverse), so the records decide. A plain cancel is refused as can't-confirm.
	prep := uuid.New()
	if _, err := r.planned(r.admin, prep, `,"mode":"prepare"`); err != nil {
		t.Fatal(err)
	}
	r.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now() WHERE id = $1`, prep)
	// A reverse that did not end cleanly, and no fresh read of the partner: the plain cancel cannot tell whether it switched over.
	rev := uuid.New()
	r.withPrimaryRead(vmRow(vmA, "primary", "prepared_for_failover", "off"), func() {
		if _, err := r.reverse(r.admin, rev, true); err != nil {
			t.Fatal(err)
		}
	})
	r.exec(`UPDATE hyperv_operations SET state = 'failed', steps = '[{"name":"fail_over","state":"done"}]'::jsonb, settled_at = now() WHERE id = $1`, rev)
	// The partner has not been read for a while: no fresh read.
	r.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.replica_status'`, r.peer)
	cancel := func(acks ...string) error {
		p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q,"mode":"cancel"}`, uuid.New(), vmA, r.peer)
		_, err := r.svc.RunWinmod(r.ctx, r.admin, WinmodInput{DeviceID: r.primary, Action: "hyperv.replica_failover_planned",
			Params: json.RawMessage(p), Confirm: "hyperv.replica_failover_planned:guest-1", Acks: acks})
		return err
	}
	// A plain cancel cannot tell whether the partner switched over (unclean reverse, partner unread): refused as can't-confirm.
	if code := conflictCode(t, cancel()); code != hyperv.CodeReplicaStateUnknown {
		t.Errorf("a plain cancel with the partner down and an unclean reverse: %s", code)
	}
	// The base confirmation cannot stand in for the risk acknowledgement: it does not force, so the cancel is still refused.
	if code := conflictCode(t, cancel("hyperv.replica_failover_planned:guest-1")); code != hyperv.CodeReplicaStateUnknown {
		t.Errorf("the base confirmation was accepted as the risk acknowledgement: %s", code)
	}
	// The forced cancel, with the typed risk acknowledgement, goes through and is recorded as forced.
	op := uuid.New()
	p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q,"mode":"cancel"}`, op, vmA, r.peer)
	if _, err := r.svc.RunWinmod(r.ctx, r.admin, WinmodInput{DeviceID: r.primary, Action: "hyperv.replica_failover_planned",
		Params: json.RawMessage(p), Confirm: "hyperv.replica_failover_planned:guest-1", Acks: []string{"SPLIT-BRAIN guest-1"}}); err != nil {
		e, _ := apperr.As(err)
		t.Fatalf("forced cancel with the risk acknowledgement: %v %v", err, e)
	}
	if got := r.str(`SELECT details::text FROM audit_log WHERE action = 'hyperv.operation_recorded' AND target_id = $1 ORDER BY occurred_at LIMIT 1`, op.String()); !strings.Contains(got, `"forced": true`) || !strings.Contains(got, "SPLIT-BRAIN guest-1") || !strings.Contains(got, `"primaryUnconfirmed": true`) {
		t.Errorf("the forced cancel's audit does not record it as forced: %s", got)
	}

	// Force must never raise two copies: when the partner's fresh read shows it has failed over, even a forced cancel is refused.
	r2 := replicaFixtureNew(t)
	pr := uuid.New()
	if _, err := r2.planned(r2.admin, pr, `,"mode":"prepare"`); err != nil {
		t.Fatal(err)
	}
	r2.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now() WHERE id = $1`, pr)
	r2.seen(r2.peer, "hv-peer.corp.example", vmRow(vmA, "primary", "failed_over", "running"), 0)
	p2 := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q,"mode":"cancel"}`, uuid.New(), vmA, r2.peer)
	if code := conflictCode(t, func() error {
		_, err := r2.svc.RunWinmod(r2.ctx, r2.admin, WinmodInput{DeviceID: r2.primary, Action: "hyperv.replica_failover_planned",
			Params: json.RawMessage(p2), Confirm: "hyperv.replica_failover_planned:guest-1", Acks: []string{"SPLIT-BRAIN guest-1"}})
		return err
	}()); code != hyperv.CodeFailoverSwitched {
		t.Errorf("a forced cancel must still refuse when the partner has failed over: %s", code)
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
		"hyperv.replica_configure_host": rbac.PermHyperVManage, "hyperv.replica_unconfigure_host": rbac.PermHyperVManage, "hyperv.replica_enable": rbac.PermHyperVManage, "hyperv.replica_status": rbac.PermHyperVView,
		"hyperv.replica_failover_test": rbac.PermHyperVManage, "hyperv.replica_failover_planned": rbac.PermHyperVDestroy, "hyperv.replica_reverse": rbac.PermHyperVDestroy,
		"hyperv.replica_remove": rbac.PermHyperVDestroy,
	} {
		if a, ok := cat.Lookup(name); !ok || a.Permission != perm {
			t.Errorf("%s: %v", name, a.Permission)
		}
	}
}
