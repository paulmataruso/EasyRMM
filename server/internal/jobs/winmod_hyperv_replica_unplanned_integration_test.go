//go:build integration

package jobs

import (
	"encoding/json"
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
)

// The unplanned failover (ADR-0115 section 6.2, W3-7b) through the real winmod path, against a real PostgreSQL. The replica host (r.peer, B)
// raises its replica while the primary (r.primary, A) is down. Each of the three gates and the typed acknowledgement refuses on its own, a read
// of the primary that is delivered refuses, and the split-brain alert opens on both hosts when both copies run and clears when one stops.

const splitBrainAck = "SPLIT-BRAIN guest-1"

func unplannedFixture(t *testing.T) *replicaFixture {
	t.Helper()
	r := replicaFixtureNew(t)
	unplannedReadWait = 300 * time.Millisecond
	// A is down: its agent has been silent for eleven minutes. B is online and holds the replica, replicating (S9: what a replica of a dead
	// primary shows).
	r.primaryDown(11 * time.Minute)
	r.seen(r.peer, "hv-peer.corp.example", vmRow(vmA, "replica", "replicating", "off"), 0)
	// A's TPM read is as old as A's silence (it cannot be read): B's own read of its replica decides, and the replica needs no key protector.
	r.vmTPM(r.primary, tpmStatus(false, false), 11*time.Minute)
	r.vmTPM(r.peer, tpmStatus(false, false), 0)
	return r
}

func (r *replicaFixture) primaryDown(silent time.Duration) {
	r.t.Helper()
	r.exec(`UPDATE devices SET agent_last_seen_at = now() - make_interval(secs => $2) WHERE id = $1`, r.primary, silent.Seconds())
}

func (r *replicaFixture) unplanned(who access.Caller, op uuid.UUID, acks []string, extra string) (*WinmodRun, error) {
	p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1","peerDeviceId":%q,"startVm":true%s}`, op, vmA, r.primary, extra)
	return r.svc.RunWinmod(r.ctx, who, WinmodInput{DeviceID: r.peer, Action: "hyperv.replica_failover_unplanned", Params: json.RawMessage(p),
		Confirm: "hyperv.replica_failover_unplanned:guest-1", Acks: acks})
}

// reads counts the server's replica_status reads of the primary.
func (r *replicaFixture) reads() int {
	return r.count(`SELECT count(*) FROM job_runs x JOIN jobs j ON j.id = x.job_id WHERE x.device_id = $1 AND j.winmod->>'action' = 'hyperv.replica_status'`, r.primary)
}

func TestWinmodHyperVReplicaUnplannedGates(t *testing.T) {
	r := unplannedFixture(t)
	recs := func() int {
		return r.count(`SELECT count(*) FROM hyperv_operations WHERE kind = 'replica_failover_unplanned'`)
	}
	refused := func(name, want string, err error) {
		t.Helper()
		if err == nil {
			t.Fatalf("%s: started", name)
		}
		if code := conflictCode(t, err); code != want {
			t.Fatalf("%s: %s, want %s (%v)", name, code, want, err)
		}
		if recs() != 0 {
			t.Fatalf("%s: a refused request left a record", name)
		}
	}

	// The typed acknowledgement: without it, or with the base confirmation pasted again, nothing is read and nothing starts.
	_, err := r.unplanned(r.admin, uuid.New(), nil, "")
	refused("no acknowledgement", hyperv.CodeSplitBrainAck, err)
	_, err = r.unplanned(r.admin, uuid.New(), []string{"hyperv.replica_failover_unplanned:guest-1"}, "")
	refused("the confirmation as acknowledgement", hyperv.CodeSplitBrainAck, err)
	if r.reads() != 0 {
		t.Error("the primary was read for a request without the acknowledgement")
	}

	// Gate 1: A's agent was in touch nine minutes ago. Refused before any read of A.
	r.primaryDown(9 * time.Minute)
	_, err = r.unplanned(r.admin, uuid.New(), []string{splitBrainAck}, "")
	refused("gate 1", hyperv.CodePrimaryOnline, err)
	if r.reads() != 0 {
		t.Error("the primary was read although its agent was in touch")
	}
	r.primaryDown(11 * time.Minute)

	// Gate 2: A has been silent, but takes the server's read. A successful read, or a read A only picked up, refuses.
	for _, settle := range []bool{true, false} {
		var since time.Time
		if err := r.db.ReadTx(r.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(r.ctx, `SELECT now()`).Scan(&since) }); err != nil {
			t.Fatal(err)
		}
		done := make(chan error, 1)
		go func() {
			run, err := r.awaitQueuedRead(r.primary, since)
			if err != nil {
				done <- err
				return
			}
			if _, err := r.svc.Poll(r.ctx, r.primary, []string{agentproto.CapJobPwsh, agentproto.CapJobParams}); err != nil || !settle {
				done <- err
				return
			}
			if _, err := r.svc.Start(r.ctx, r.primary, run); err != nil {
				done <- err
				return
			}
			data := fmt.Sprintf(`{"scope":"host","host":{"fqdn":"hv-host.corp.example","truncated":false,"vms":[%s]},"vm":null}`, vmRow(vmA, "primary", "replicating", "running"))
			done <- r.svc.Result(r.ctx, r.primary, run, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0),
				Stdout: "EASYRMM-WINMOD-RESULT-V1 " + fmt.Sprintf(`{"ok":true,"version":1,"data":%s,"error":null}`, data) + "\n"})
		}()
		_, err = r.unplanned(r.admin, uuid.New(), []string{splitBrainAck}, "")
		if gerr := <-done; gerr != nil {
			t.Fatal(gerr)
		}
		refused(fmt.Sprintf("gate 2 (settled %v)", settle), hyperv.CodePrimaryOnline, err)
		if e, _ := apperr.As(err); e == nil || !strings.Contains(e.Message, "answered") {
			t.Errorf("gate 2 refused for another reason: %v", err)
		}
	}
	r.exec(`UPDATE job_runs SET status = 'canceled', finished_at = now() WHERE device_id = $1 AND status IN ('queued', 'sent', 'running')`, r.primary)

	// Gate 3: B's own read shows the replica in a state the table does not allow, or there is no fresh read of B.
	for name, c := range map[string]struct {
		rows string
		age  time.Duration
		want string
	}{
		"failed over already": {vmRow(vmA, "replica", "failed_over_waiting_completion", "running"), 0, "replica_state"},
		"suspended":           {vmRow(vmA, "replica", "suspended", "off"), 0, "replica_state"},
		"not a replica":       {vmRow(vmA, "primary", "replicating", "running"), 0, "replica_state"},
		"no fresh read":       {vmRow(vmA, "replica", "replicating", "off"), 10 * time.Minute, hyperv.CodeReplicaStateUnknown},
		"a test replica":      {vmRow(vmA, "replica", "replicating", "off") + "," + strings.Replace(vmRow(vmB, "test_replica", "replicating", "off"), "guest-1", "guest-1 - Replica", 1), 0, hyperv.CodeReplicaTestOpen},
	} {
		r.seen(r.peer, "hv-peer.corp.example", c.rows, c.age)
		_, err = r.unplanned(r.admin, uuid.New(), []string{splitBrainAck}, "")
		refused("gate 3, "+name, c.want, err)
	}
	r.seen(r.peer, "hv-peer.corp.example", vmRow(vmA, "replica", "replicating", "off"), 0)

	// The TPM (W3-6a): A cannot be read, so B's own read of its replica decides. A replica B cannot open is refused, and so is one B has not read.
	r.vmTPM(r.peer, strings.Replace(strings.Replace(tpmStatus(true, false), `"hostCanOpen":true`, `"hostCanOpen":false`, 1), `"ownerHere":true`, `"ownerHere":false`, 1), 0)
	_, err = r.unplanned(r.admin, uuid.New(), []string{splitBrainAck}, "")
	refused("TPM the replica host cannot open", hyperv.CodeTPMDestinationCannotOpen, err)
	r.vmTPM(r.peer, tpmStatus(false, false), 11*time.Minute)
	_, err = r.unplanned(r.admin, uuid.New(), []string{splitBrainAck}, "")
	refused("no TPM read", hyperv.CodeTPMStateUnknown, err)
	r.vmTPM(r.peer, tpmStatus(false, false), 0)

	// F2: the records name another primary.
	other := r.winmodDevice("HV-OTHER", "windows")
	r.exec(`INSERT INTO hyperv_operations (id, organization_id, site_id, device_id, peer_device_ids, kind, action, vm_id, vm_name, host_name, state, created_at, settled_at)
		VALUES ($1, $2, $3, $4, ARRAY[$5::uuid], 'replica_enable', 'hyperv.replica_enable', $6, 'guest-1', 'HV-OTHER', 'succeeded', now() - interval '1 day', now() - interval '1 day')`,
		uuid.New(), r.acme, r.hq, other, r.peer, vmA)
	_, err = r.unplanned(r.admin, uuid.New(), []string{splitBrainAck}, "")
	refused("another primary on record", hyperv.CodeReplicaPeerMismatch, err)
	r.exec(`DELETE FROM hyperv_operations WHERE device_id = $1`, other)

	// A Technician holds no hyperv.destroy.
	if _, err := r.unplanned(r.tech, uuid.New(), []string{splitBrainAck}, ""); err == nil {
		t.Fatal("a Technician failed over")
	}

	// All gates open: the record is B's, names A as its peer, the host is told A's name, and the audit row carries the acknowledgement.
	op := uuid.New()
	point := uuid.NewString()
	run, err := r.unplanned(r.admin, op, []string{splitBrainAck}, fmt.Sprintf(`,"recoveryPointId":%q`, point))
	if err != nil {
		t.Fatalf("the unplanned failover was refused: %v", err)
	}
	if r.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND device_id = $2 AND peer_device_ids = ARRAY[$3::uuid] AND kind = 'replica_failover_unplanned'
		AND detail->>'recoveryPointId' = $4`, op, r.peer, r.primary, point) != 1 {
		t.Error("no record on B naming A")
	}
	p := r.jobParams(run.JobID)
	if p["_primaryServer"] != "HV-HOST" {
		t.Errorf("the host is not told the primary: %v", p["_primaryServer"])
	}
	for _, dev := range []uuid.UUID{r.peer, r.primary} {
		got := r.str(`SELECT coalesce(string_agg(details::text, ' '), '') FROM audit_log WHERE device_id = $1 AND target_id = $2`, dev, op.String())
		if !strings.Contains(got, splitBrainAck) || !strings.Contains(got, "primaryLastSeen") {
			t.Errorf("the audit on %s lacks the acknowledgement or A's last contact: %s", dev, got)
		}
	}
	// The read of A stays queued: when A comes back it is read at once.
	if got := r.str(`SELECT x.status FROM job_runs x JOIN jobs j ON j.id = x.job_id WHERE x.device_id = $1 AND j.winmod->>'action' = 'hyperv.replica_status'
		ORDER BY x.created_at DESC LIMIT 1`, r.primary); got != "queued" {
		t.Errorf("the read of the primary is %s, not left queued", got)
	}
}

// inventory stores a host's inventory, listing the VM in that state ("" for not listed), taken that long ago.
func (r *replicaFixture) inventory(dev uuid.UUID, state string, age time.Duration) {
	r.t.Helper()
	vms := "[]"
	if state != "" {
		vms = fmt.Sprintf(`[{"id":%q,"name":"guest-1","state":%q}]`, vmA, state)
	}
	r.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.inventory'`, dev)
	r.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', 'hyperv.inventory', '', now() - make_interval(secs => $2), false, $3)`,
		dev, age.Seconds(), fmt.Sprintf(`{"total":1,"truncated":false,"vms":%s}`, vms))
}

func TestWinmodHyperVReplicaSplitBrainAlert(t *testing.T) {
	r := unplannedFixture(t)
	op := uuid.New()
	run, err := r.unplanned(r.admin, op, []string{splitBrainAck}, "")
	if err != nil {
		t.Fatal(err)
	}
	r.complete(r.peer, run.RunID, hvLine(true, fmt.Sprintf(startedResult, op), ""))
	// The failover finished a while ago (the record is older than the reads below).
	r.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now() - interval '10 minutes', created_at = now() - interval '20 minutes' WHERE id = $1`, op)
	alerts := func(status string) int {
		return r.count(`SELECT count(*) FROM alerts WHERE kind = $1 AND subject = $2 AND severity = 'critical' AND ($3 = '' OR status = $3)`, hyperv.AlertSplitBrain, op.String(), status)
	}
	tick := func() {
		t.Helper()
		if err := r.hv.Tick(r.ctx); err != nil {
			t.Fatal(err)
		}
	}
	// A is down: B runs the VM, A's last read is from before the failover. Nothing opens.
	r.inventory(r.peer, "running", 0)
	r.inventory(r.primary, "running", time.Hour)
	tick()
	if alerts("") != 0 {
		t.Fatal("an alert opened while A was down")
	}
	// A comes back and its copy runs (S9: automatic start), next to B's. The watcher asks for A's read; once it is in, the alert opens on both
	// hosts and is audited on both.
	r.exec(`UPDATE devices SET agent_last_seen_at = now() WHERE id = $1`, r.primary)
	before := r.starts
	tick()
	if r.starts == before {
		t.Error("the watcher did not ask for A's read")
	}
	r.inventory(r.primary, "running", 0)
	tick()
	if alerts("") != 2 || r.count(`SELECT count(DISTINCT device_id) FROM alerts WHERE kind = $1 AND subject = $2`, hyperv.AlertSplitBrain, op.String()) != 2 {
		t.Fatalf("the split-brain alert is not open on both hosts: %d", alerts(""))
	}
	if r.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.replica_split_brain' AND target_id = $1`, op.String()) != 2 {
		t.Error("the alert is not audited on both hosts")
	}
	// A second pass opens nothing more.
	tick()
	if alerts("") != 2 {
		t.Errorf("a second pass opened %d alerts", alerts(""))
	}
	// Hyper-V paused A's copy (S9): still live, still open.
	time.Sleep(10 * time.Millisecond)
	r.inventory(r.primary, "paused_critical", 0)
	tick()
	if alerts("resolved") != 0 {
		t.Fatal("a paused old copy cleared the alert")
	}
	// The person turned A's copy off: the next read clears it on both hosts.
	r.inventory(r.primary, "off", 0)
	tick()
	if alerts("resolved") != 2 {
		t.Fatalf("the alert did not clear: %d resolved", alerts("resolved"))
	}
	if r.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.replica_split_brain_cleared' AND target_id = $1`, op.String()) != 2 {
		t.Error("the clearing is not audited on both hosts")
	}
	// The old copy is removed: the failover is no longer watched.
	r.inventory(r.primary, "", 0)
	tick()
	if r.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND detail ? 'splitBrainDone'`, op) != 1 {
		t.Error("the failover is still watched after A's copy is gone")
	}
}

// Protecting the VM again after an unplanned failover: the old copy on A must be gone first (S9), and it is removed only when B's read shows
// it holds the VM failed over.
func TestWinmodHyperVReplicaOldCopy(t *testing.T) {
	r := unplannedFixture(t)
	op := uuid.New()
	run, err := r.unplanned(r.admin, op, []string{splitBrainAck}, "")
	if err != nil {
		t.Fatal(err)
	}
	r.complete(r.peer, run.RunID, hvLine(true, fmt.Sprintf(startedResult, op), ""))
	r.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now() WHERE id = $1`, op)
	r.exec(`UPDATE devices SET agent_last_seen_at = now() WHERE id = $1`, r.primary)
	r.seen(r.primary, "hv-host.corp.example", vmRow(vmA, "primary", "error", "off"), 0)
	// Rolling a failover back and completing it run on B and are audited on both hosts.
	r.seen(r.peer, "hv-peer.corp.example", vmRow(vmA, "replica", "failed_over_waiting_completion", "running"), 0)
	for _, action := range []string{"hyperv.replica_failover_rollback", "hyperv.replica_failover_complete"} {
		if _, err := r.run(r.admin, r.peer, action, fmt.Sprintf(`{"vmId":%q,"vmName":"guest-1"}`, vmA), action+":guest-1"); err != nil {
			t.Fatalf("%s: %v", action, err)
		}
		for _, dev := range []uuid.UUID{r.primary, r.peer} {
			if r.count(`SELECT count(*) FROM audit_log WHERE device_id = $1 AND action = $2`, dev, action+"_requested") != 1 {
				t.Errorf("%s is not audited on %s", action, dev)
			}
		}
	}
	remove := func(who access.Caller) error {
		p := fmt.Sprintf(`{"vmId":%q,"vmName":"guest-1","peerDeviceId":%q}`, vmA, r.peer)
		_, err := r.run(who, r.primary, "hyperv.vm_remove_old_copy", p, "hyperv.vm_remove_old_copy:guest-1")
		return err
	}
	// B has not failed over (its read shows a replica that replicates): the copy on A is not an old copy.
	r.seen(r.peer, "hv-peer.corp.example", vmRow(vmA, "replica", "replicating", "off"), 0)
	if code := conflictCode(t, remove(r.admin)); code != hyperv.CodeNotFailedOver {
		t.Errorf("B not failed over: %s", code)
	}
	r.seen(r.peer, "hv-peer.corp.example", vmRow(vmA, "replica", "failed_over_waiting_completion", "running"), 10*time.Minute)
	if code := conflictCode(t, remove(r.admin)); code != hyperv.CodeReplicaStateUnknown {
		t.Errorf("no fresh read of B: %s", code)
	}
	r.seen(r.peer, "hv-peer.corp.example", vmRow(vmA, "replica", "failed_over_waiting_completion", "running"), 0)
	// A plain reverse on B while A's inventory lists the old copy: refused, so a failed reverse cannot change B's replica server (S9).
	r.inventory(r.primary, "off", 0)
	if _, err := r.reverse(r.admin, uuid.New(), false); conflictCode(t, err) != hyperv.CodeOldCopyPresent {
		t.Errorf("a reverse with the old copy on A: %v", err)
	}
	r.inventory(r.primary, "off", 10*time.Minute)
	if _, err := r.reverse(r.admin, uuid.New(), false); conflictCode(t, err) != hyperv.CodeReplicaStateUnknown {
		t.Errorf("a reverse with no fresh read of A: %v", err)
	}
	if err := remove(r.tech); err == nil {
		t.Error("a Technician removed the old copy")
	}
	if err := remove(r.admin); err != nil {
		t.Fatalf("the removal was refused: %v", err)
	}
	for _, dev := range []uuid.UUID{r.primary, r.peer} {
		if r.count(`SELECT count(*) FROM audit_log WHERE device_id = $1 AND action = 'hyperv.old_copy_remove_requested'`, dev) != 1 {
			t.Errorf("the removal is not audited on %s", dev)
		}
	}
	// The old copy is gone from A's read: the reverse is let through.
	r.inventory(r.primary, "", 0)
	if _, err := r.reverse(r.admin, uuid.New(), false); err != nil {
		t.Errorf("the reverse after the old copy went: %v", err)
	}
}
