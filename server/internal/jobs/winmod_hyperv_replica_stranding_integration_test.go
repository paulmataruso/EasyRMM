//go:build integration

package jobs

import (
	"errors"
	"fmt"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Fault injection of the planned failover (wave 2, WP-R): every way the primary could be stranded off and prepared, and the split brain, each
// answered from the VM's REAL replication on the hosts and not from the terminal state of a record.

// prepared makes the state of the first half: the preparation ran on the primary and succeeded, and the primary really is prepared and off.
func (r *replicaFixture) prepared(t *testing.T) uuid.UUID {
	t.Helper()
	prep := uuid.New()
	if _, err := r.planned(r.admin, prep, `,"mode":"prepare"`); err != nil {
		e, _ := apperr.As(err)
		t.Fatalf("prepare: %v %v", err, e)
	}
	r.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now() WHERE id = $1`, prep)
	// A fresh read of the primary, taken after the preparation settled: the switch-over's F1 gate rests on a reading of the primary taken just
	// before it (as the Replication view forces at confirm time), not on the preparation record, so the seeded read must be recent and newer
	// than the prepare op or the gate refuses it (replica_state_unknown).
	r.seen(r.primary, "hv-host.corp.example", vmRow(vmA, "primary", "prepared_for_failover", "off"), 0)
	return prep
}

func (r *replicaFixture) cancel() error {
	_, err := r.planned(r.admin, uuid.New(), `,"mode":"cancel"`)
	return err
}

// B1: the switch-over's reversal failed (the replica host failed over, then the reversal failed), and it was rolled back: the replica host is a
// replica again, and the primary can be canceled. Whatever the record of the failed reverse says, the real state of the replica host decides.
func TestReplicaStrandingFailedReverseCanStillBeCancelled(t *testing.T) {
	for _, st := range []string{"failed", "abandoned", "rolled_back", "interrupted"} {
		r := replicaFixtureNew(t)
		r.prepared(t)
		sw := uuid.New()
		if _, err := r.switchOver(r.admin, sw, vmRow(vmA, "primary", "prepared_for_failover", "off")); err != nil {
			t.Fatalf("%s: %v", st, err)
		}
		// The failover step was done, the reversal failed; the record ends as st says.
		settled := "now()"
		if st == "interrupted" {
			settled = "NULL"
		}
		r.exec(`UPDATE hyperv_operations SET state = $2, settled_at = `+settled+`, steps = '[{"name":"fail_over","state":"done"},{"name":"reverse","state":"failed"},{"name":"start","state":"pending"}]'::jsonb WHERE id = $1`, sw, st)
		if st == "interrupted" {
			// An interrupted switch-over is open on the replica host: it blocks, and a person closes it.
			if code := conflictCode(t, r.cancel()); code != "vm_operation_open" {
				t.Errorf("%s: cancel while the switch-over is open: %s", st, code)
			}
			r.exec(`UPDATE hyperv_operations SET state = 'abandoned', settled_at = now() WHERE id = $1`, sw)
		}
		// The replica host has not been read, and the record shows the failover began: never on a guess.
		if st != "rolled_back" {
			if code := conflictCode(t, r.cancel()); code != hyperv.CodeReplicaStateUnknown {
				t.Errorf("%s: cancel with no read of the replica host: %s", st, code)
			}
		}
		// The replica host is read afresh, and it is failed over (reversal failed, nothing rolled back): cancel would run two copies. The read
		// must be newer than the just-settled reverse record, or F3 rightly distrusts it and the records (which cannot tell) decide instead.
		r.seen(r.peer, "hv-peer.corp.example", vmRow(vmA, "replica", "failed_over_waiting_completion", "off"), 0)
		if code := conflictCode(t, r.cancel()); code != hyperv.CodeFailoverSwitched {
			t.Errorf("%s: cancel with the replica host failed over: %s", st, code)
		}
		// ... and the way out is a reverse again (the host's table judges it), or the rollback of the failover.
		if _, err := r.reverse(r.admin, uuid.New(), false); err != nil {
			t.Errorf("%s: a reverse retry: %v", st, err)
		}
		r.exec(`UPDATE hyperv_operations SET state = 'abandoned', settled_at = now() WHERE settled_at IS NULL`)
		// The rollback canceled the failover: a fresh read shows the replica host replicating again, and the primary is canceled.
		r.seen(r.peer, "hv-peer.corp.example", vmRow(vmA, "replica", "replicating", "off"), 0)
		if err := r.cancel(); err != nil {
			e, _ := apperr.As(err)
			t.Errorf("%s: cancel once the replica host replicates again: %v %v", st, err, e)
		}
	}
}

// B2: the preparation's result was lost (the record is unknown, abandoned or failed), but the host really is prepared: cancel still works, from
// whatever the record says, because the host's own table (primary, prepared) is the rule.
func TestReplicaStrandingLostPrepareCanBeCancelled(t *testing.T) {
	for _, st := range []string{"abandoned", "failed", "unknown", "canceled"} {
		r := replicaFixtureNew(t)
		prep := uuid.New()
		if _, err := r.planned(r.admin, prep, `,"mode":"prepare"`); err != nil {
			t.Fatal(err)
		}
		settled := "now()"
		if st == "unknown" {
			settled = "NULL"
		}
		r.exec(`UPDATE hyperv_operations SET state = $2, settled_at = `+settled+` WHERE id = $1`, prep, st)
		if st == "unknown" {
			// An open record on the primary itself blocks a new operation on the VM: closing it is the person's act (op_close), which settles it.
			if code := conflictCode(t, r.cancel()); code != "vm_operation_open" {
				t.Errorf("%s: cancel while the record is open: %s", st, code)
			}
			r.exec(`UPDATE hyperv_operations SET state = 'abandoned', settled_at = now() WHERE id = $1`, prep)
		}
		r.seen(r.peer, "hv-peer.corp.example", vmRow(vmA, "replica", "replicating", "off"), time.Minute)
		if err := r.cancel(); err != nil {
			e, _ := apperr.As(err)
			t.Errorf("%s: cancel of a prepared primary whose preparation record is not succeeded: %v %v", st, err, e)
		}
	}
	// A cancel that itself failed or was closed leaves the primary prepared: cancel again.
	r := replicaFixtureNew(t)
	// The primary is really prepared (a succeeded preparation names the peer), so a cancel has a real replica host to rest on.
	r.prepared(t)
	c1 := uuid.New()
	if _, err := r.planned(r.admin, c1, `,"mode":"cancel"`); err != nil {
		t.Fatal(err)
	}
	r.exec(`UPDATE hyperv_operations SET state = 'failed', settled_at = now() WHERE id = $1`, c1)
	if err := r.cancel(); err != nil {
		t.Errorf("cancel again after a cancel that failed: %v", err)
	}
}

// B3: the replica host is offline, old, or restarting: the cancel is a local act on the primary and does not need it.
func TestReplicaStrandingCancelNeedsNoPeerOnline(t *testing.T) {
	r := replicaFixtureNew(t)
	r.prepared(t)
	r.exec(`UPDATE devices SET agent_last_seen_at = now() - interval '2 hours' WHERE id = $1`, r.peer)
	if err := r.cancel(); err != nil {
		e, _ := apperr.As(err)
		t.Errorf("cancel with the replica host offline: %v %v", err, e)
	}
	// Anything else that names the other host still needs it to answer (the cancel's record is settled first: one operation per VM).
	r.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now() WHERE settled_at IS NULL`)
	if code := conflictCode(t, func() error { _, err := r.planned(r.admin, uuid.New(), `,"mode":"prepare"`); return err }()); code != "peer_offline" {
		t.Errorf("a preparation with the replica host offline: %s", code)
	}
	r.exec(`UPDATE devices SET agent_last_seen_at = now(), agent_version = '1.0.0-rc.1' WHERE id = $1`, r.peer)
	if err := r.cancel(); err != nil {
		t.Errorf("cancel with the replica host's agent too old: %v", err)
	}
}

// B4: the caller needs the action's permission on the other host's site too.
func TestReplicaPeerNeedsPermissionAtItsSite(t *testing.T) {
	r := replicaFixtureNew(t)
	r.allow(true)
	far := r.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Far') RETURNING id`, r.acme)
	farDev := r.device(far, "HV-FAR", "windows")
	r.setVersion(farDev, hvAgent)
	r.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', 'hyperv.inventory', '', now(), false, '{"total":0,"truncated":false,"vms":[]}')`, farDev)
	jobs := func() int { return r.count(`SELECT count(*) FROM jobs`) }
	j0 := jobs()
	// A person who is read-only in the whole organization and a site administrator of the first site only: the other site's host is visible to
	// them (it is in their organization) but they hold no permission there.
	mixed := r.user("mixed@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: r.acme}, rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: r.acme, SiteID: r.hq})
	// A site administrator of the first site alone cannot even see the other site's host: refused as not found.
	{
		p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q}`, uuid.New(), vmA, farDev)
		if _, err := r.run(r.siteAdmin, r.primary, "hyperv.replica_failover_planned", p, "hyperv.replica_failover_planned:guest-1"); err == nil {
			t.Error("a site administrator named another site's host")
		}
	}
	// The person with a mixed assignment names the other site's host as the peer.
	for name, f := range map[string]func() error{
		"enable": func() error {
			p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q,"replicaServer":"hv-far"}`, uuid.New(), vmA, farDev)
			_, err := r.run(mixed, r.primary, "hyperv.replica_enable", p, "hyperv.replica_enable:guest-1")
			return err
		},
		"prepare": func() error {
			p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q}`, uuid.New(), vmA, farDev)
			_, err := r.run(mixed, r.primary, "hyperv.replica_failover_planned", p, "hyperv.replica_failover_planned:guest-1")
			return err
		},
		"cancel": func() error {
			p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q,"mode":"cancel"}`, uuid.New(), vmA, farDev)
			_, err := r.run(mixed, r.primary, "hyperv.replica_failover_planned", p, "hyperv.replica_failover_planned:guest-1")
			return err
		},
		"switch": func() error {
			p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q,"switchOver":true}`, uuid.New(), vmA, farDev)
			_, err := r.run(mixed, r.primary, "hyperv.replica_reverse", p, "hyperv.replica_reverse:guest-1")
			return err
		},
	} {
		if err := f(); err == nil || !errors.Is(err, apperr.ErrForbidden) {
			t.Errorf("%s with a peer at a site the caller has no permission on: %v", name, err)
		}
	}
	if jobs() != j0 || r.count(`SELECT count(*) FROM hyperv_operations`) != 0 {
		t.Error("a refused request left a job or a record")
	}
	// An organization administrator may use both sites, and a site administrator may use a peer of the site.
	p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q,"replicaServer":"hv-far"}`, uuid.New(), vmA, farDev)
	if _, err := r.run(r.admin, r.primary, "hyperv.replica_enable", p, "hyperv.replica_enable:guest-1"); err != nil {
		e, _ := apperr.As(err)
		t.Errorf("an organization administrator: %v %v", err, e)
	}
	r.exec(`UPDATE hyperv_operations SET state = 'abandoned', settled_at = now()`)
	p = fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q,"replicaServer":"hv-peer"}`, uuid.New(), vmA, r.peer)
	if _, err := r.run(mixed, r.primary, "hyperv.replica_enable", p, "hyperv.replica_enable:guest-1"); err != nil {
		e, _ := apperr.As(err)
		t.Errorf("a site administrator with a peer of the same site: %v %v", err, e)
	}
	r.exec(`UPDATE hyperv_operations SET state = 'abandoned', settled_at = now()`)
	p = fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q}`, uuid.New(), vmA, r.peer)
	if _, err := r.run(mixed, r.primary, "hyperv.replica_failover_planned", p, "hyperv.replica_failover_planned:guest-1"); err != nil {
		e, _ := apperr.As(err)
		t.Errorf("a site administrator, a destroying action, a peer of the same site: %v %v", err, e)
	}
}

// B5: the preparation was canceled outside EasyRMM (the primary runs again, replicating) while the record still says succeeded: switching over is
// refused, because it would raise an old copy while the primary is live.
func TestReplicaSplitBrainSwitchRefusedWhenPrimaryRunsAgain(t *testing.T) {
	r := replicaFixtureNew(t)
	r.prepared(t)
	for name, row := range map[string]string{
		"canceled outside":       vmRow(vmA, "primary", "replicating", "off"),
		"canceled and restarted": vmRow(vmA, "primary", "replicating", "running"),
		"prepared but running":   vmRow(vmA, "primary", "prepared_for_failover", "running"),
	} {
		// Under F1 (ADR-0117) the server takes its own fresh read of the primary just before the switch, so the gate always reaches the content
		// check this case proves: the switch-over is refused because the primary is not really prepared and off (it is replicating or running).
		if code := conflictCode(t, func() error { _, err := r.switchOver(r.admin, uuid.New(), row); return err }()); code != hyperv.CodeFailoverNotPrepared {
			t.Errorf("%s: %s", name, code)
		}
	}
	// A primary the server cannot read right now (it is offline or does not answer) is no evidence: the F1 prelude refuses the switch-over as
	// unconfirmed rather than fall through to a stale read. (The prelude's own fail-safe is proven end to end in TestWinmodHyperVReplicaSwitchOverPrimaryRead.)
	if code := conflictCode(t, func() error { _, err := r.reverse(r.admin, uuid.New(), true); return err }()); code != codePrimaryUnconfirmed {
		t.Errorf("a primary that cannot be read now: %s", code)
	}
	// A preparation that is too old (the record), even with a fresh read of a really-prepared primary.
	r.exec(`UPDATE hyperv_operations SET settled_at = now() - interval '2 hours' WHERE kind = 'replica_failover_planned'`)
	if code := conflictCode(t, func() error {
		_, err := r.switchOver(r.admin, uuid.New(), vmRow(vmA, "primary", "prepared_for_failover", "off"))
		return err
	}()); code != hyperv.CodeFailoverStale {
		t.Errorf("a stale preparation: %s", code)
	}
	// And a fresh read over a primary that is really prepared goes through.
	r.exec(`UPDATE hyperv_operations SET settled_at = now() WHERE kind = 'replica_failover_planned'`)
	if _, err := r.switchOver(r.admin, uuid.New(), vmRow(vmA, "primary", "prepared_for_failover", "off")); err != nil {
		e, _ := apperr.As(err)
		t.Errorf("a prepared primary: %v %v", err, e)
	}
}

// A test failover still running on the replica host stops the switch-over (Hyper-V would only refuse it halfway).
func TestReplicaSwitchRefusedWhileATestReplicaExists(t *testing.T) {
	r := replicaFixtureNew(t)
	r.prepared(t)
	r.seen(r.peer, "hv-peer.corp.example", vmRow(vmA, "replica", "replicating", "off")+","+vmRow("33333333-3333-3333-3333-333333333333", "test_replica", "replicating", "running"), time.Minute)
	if code := conflictCode(t, func() error {
		_, err := r.switchOver(r.admin, uuid.New(), vmRow(vmA, "primary", "prepared_for_failover", "off"))
		return err
	}()); code != hyperv.CodeReplicaTestOpen {
		t.Errorf("a test replica on the replica host: %s", code)
	}
	r.seen(r.peer, "hv-peer.corp.example", vmRow(vmA, "replica", "replicating", "off"), time.Minute)
	if _, err := r.switchOver(r.admin, uuid.New(), vmRow(vmA, "primary", "prepared_for_failover", "off")); err != nil {
		t.Errorf("without it: %v", err)
	}
}

// M4: removing a replication or starting a test is refused while a planned failover of the VM is in flight; stopping a test never is.
func TestReplicaRemoveAndTestRefusedDuringAFailover(t *testing.T) {
	r := replicaFixtureNew(t)
	remove := func(dev uuid.UUID) error {
		_, err := r.run(r.admin, dev, "hyperv.replica_remove", fmt.Sprintf(`{"vmId":%q,"vmName":"guest-1"}`, vmA), "hyperv.replica_remove:guest-1")
		return err
	}
	test := func(dev uuid.UUID, mode string) error {
		_, err := r.run(r.admin, dev, "hyperv.replica_failover_test", fmt.Sprintf(`{"vmId":%q,"vmName":"guest-1","mode":%q}`, vmA, mode), "hyperv.replica_failover_test:guest-1")
		return err
	}
	// Nothing in flight: both go through (they make no record).
	if err := remove(r.peer); err != nil {
		t.Errorf("remove with nothing in flight: %v", err)
	}
	prep := r.prepared(t)
	// Prepared on the primary, not switched over: removing on the replica host (or on the primary) or testing on the replica host is refused.
	for name, f := range map[string]func() error{
		"remove on the replica host": func() error { return remove(r.peer) },
		"remove on the primary":      func() error { return remove(r.primary) },
		"test on the replica host":   func() error { return test(r.peer, "start") },
	} {
		if code := conflictCode(t, f()); code != hyperv.CodeReplicaInFlight {
			t.Errorf("%s between the preparation and the switch-over: %s", name, code)
		}
	}
	if err := test(r.peer, "stop"); err != nil {
		t.Errorf("stopping a test is always allowed: %v", err)
	}
	// Canceled: free again.
	r.seen(r.peer, "hv-peer.corp.example", vmRow(vmA, "replica", "replicating", "off"), time.Minute)
	c := uuid.New()
	if _, err := r.planned(r.admin, c, `,"mode":"cancel"`); err != nil {
		t.Fatal(err)
	}
	r.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now() WHERE id = $1`, c)
	if err := remove(r.peer); err != nil {
		t.Errorf("remove after the cancel: %v", err)
	}
	_ = prep
	// The plain actions still make no record.
	if r.count(`SELECT count(*) FROM hyperv_operations WHERE kind NOT IN ('replica_failover_planned', 'replica_reverse', 'replica_enable')`) != 0 {
		t.Error("a plain action made a record")
	}
}

// M1 and M2: a replica server with dots must be the host's own reported full name; the other host's replica_configure operation blocks too.
func TestReplicaServerNameAndPeerConfigureBusy(t *testing.T) {
	r := replicaFixtureNew(t)
	r.allow(true)
	enable := func(server string) error {
		p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q,"replicaServer":%q}`, uuid.New(), vmA, r.peer, server)
		_, err := r.run(r.admin, r.primary, "hyperv.replica_enable", p, "hyperv.replica_enable:guest-1")
		return err
	}
	if code := conflictCode(t, enable("hv-peer.attacker.example")); code != "replica_server_mismatch" {
		t.Errorf("another domain's host with the same first label: %s", code)
	}
	r.seen(r.peer, "", "", 2*time.Hour)
	if code := conflictCode(t, enable("hv-peer.corp.example")); code != hyperv.CodeReplicaServer {
		t.Errorf("a full name the host never reported: %s", code)
	}
	r.seen(r.peer, "hv-peer.corp.example", "", 2*time.Hour)
	// M2: the other host is being set up as a replica host.
	cfg := uuid.New()
	if _, err := r.configure(r.admin, cfg); err != nil {
		e, _ := apperr.As(err)
		t.Fatalf("configure: %v %v", err, e)
	}
	if code := conflictCode(t, enable("hv-peer")); code != "vm_operation_open" {
		t.Errorf("the other host's replica_configure is open: %s", code)
	}
	r.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now() WHERE id = $1`, cfg)
	if err := enable("hv-peer.corp.example"); err != nil {
		e, _ := apperr.As(err)
		t.Errorf("the reported full name: %v %v", err, e)
	}
}

// The console's Recover of a stranded switch-over (ADR-0115 section 6.3) is two ordinary requests: the replica host's Roll back of the
// interrupted switch-over, then, once its record has ended rolled back, the primary's cancel. Both are accepted by the gates as the console
// sends them; the cancel it must not send earlier (while the switch-over is still open) is refused.
func TestReplicaRecoverSendsWhatTheGatesAccept(t *testing.T) {
	r := replicaFixtureNew(t)
	r.prepared(t)
	sw := uuid.New()
	if _, err := r.switchOver(r.admin, sw, vmRow(vmA, "primary", "prepared_for_failover", "off")); err != nil {
		t.Fatal(err)
	}
	r.exec(`UPDATE hyperv_operations SET state = 'interrupted', steps = '[{"name":"fail_over","state":"done"},{"name":"reverse","state":"pending"},{"name":"start","state":"pending"}]'::jsonb WHERE id = $1`, sw)
	cancel := func() error {
		_, err := r.planned(r.admin, uuid.New(), `,"mode":"cancel","startAfter":true`)
		return err
	}
	if code := conflictCode(t, cancel()); code != "vm_operation_open" {
		t.Errorf("a cancel before the roll back: %s", code)
	}
	// Step 1, on the replica host.
	p := fmt.Sprintf(`{"opId":%q,"epoch":1,"vmName":"guest-1"}`, sw)
	if _, err := r.run(r.admin, r.peer, "hyperv.op_rollback", p, "hyperv.op_rollback:guest-1"); err != nil {
		e, _ := apperr.As(err)
		t.Fatalf("the roll back: %v %v", err, e)
	}
	r.exec(`UPDATE hyperv_operations SET state = 'rolled_back', settled_at = now() WHERE id = $1`, sw)
	// Step 2, on the primary, with no read of the replica host since: the record of the rolled-back switch-over is enough.
	if err := cancel(); err != nil {
		e, _ := apperr.As(err)
		t.Errorf("the cancel after the roll back: %v %v", err, e)
	}
}

// Suspending, resuming and resynchronizing change a replication, so they are refused while a failover of the virtual machine is in flight.
func TestReplicaSuspendResumeResyncRefusedDuringAFailover(t *testing.T) {
	r := replicaFixtureNew(t)
	send := func(action, confirm string) error {
		_, err := r.run(r.admin, r.primary, "hyperv."+action, fmt.Sprintf(`{"vmId":%q,"vmName":"guest-1"}`, vmA), confirm)
		return err
	}
	all := map[string]string{"replica_suspend": "hyperv.replica_suspend:guest-1", "replica_resume": "", "replica_resync": "hyperv.replica_resync:guest-1"}
	for action, confirm := range all {
		if err := send(action, confirm); err != nil {
			t.Errorf("%s with nothing in flight: %v", action, err)
		}
	}
	r.prepared(t)
	for action, confirm := range all {
		if code := conflictCode(t, send(action, confirm)); code != hyperv.CodeReplicaInFlight {
			t.Errorf("%s during a failover: %s", action, code)
		}
	}
}
