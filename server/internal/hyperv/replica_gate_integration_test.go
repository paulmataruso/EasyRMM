//go:build integration

package hyperv

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// The failover rules read the VM's real replication from the stored host-wide replica_status and the operation records, on the real database:
// this exercises the SQL and clock semantics the pure order tests cannot (readReplicaHost's two ages, realReplicaPeer, newestOpAge), and proves
// the three second-round fixes end to end:
//   - F1: a read of the primary that still shows it prepared and off, but is older than the tight switch window (on the real clock), REFUSES.
//   - F2: a cancel naming a third host (not the VM's real replica host) REFUSES.
//   - F3: a "replica" read of the replica host older than a succeeded switch-over record REFUSES the cancel (the records decide).
func TestReplicaGateDB(t *testing.T) {
	inst := testdb.New(t)
	db := inst.DB
	ctx := context.Background()

	id := func(sql string, args ...any) uuid.UUID {
		t.Helper()
		var out uuid.UUID
		if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(ctx, sql, args...).Scan(&out) }); err != nil {
			t.Fatal(err)
		}
		return out
	}
	exec := func(sql string, args ...any) {
		t.Helper()
		if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(ctx, sql, args...); return err }); err != nil {
			t.Fatal(err)
		}
	}

	org := id(`INSERT INTO organizations (name) VALUES ('Replica Co') RETURNING id`)
	site := id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org)
	dev := func(name string) uuid.UUID {
		key := make([]byte, 32)
		if _, err := rand.Read(key); err != nil {
			t.Fatal(err)
		}
		return id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at)
			VALUES ($1, $2, $3, $3, 'windows', $4, now()) RETURNING id`, org, site, name, key)
	}
	a, b, c := dev("HV-A"), dev("HV-B"), dev("HV-C")
	vm := uuid.NewString()

	// setSnap upserts a device's host-wide replica_status snapshot, taken ageSec ago, listing this VM in the given mode/state/power.
	setSnap := func(device uuid.UUID, ageSec float64, mode, state, power string) {
		data, err := json.Marshal(map[string]any{"scope": "host", "host": map[string]any{
			"fqdn": "hv.example", "truncated": false,
			"vms": []map[string]any{{"id": vm, "name": "vm", "state": state, "mode": mode, "health": "normal", "power": power}},
		}})
		if err != nil {
			t.Fatal(err)
		}
		exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, data)
			VALUES ($1, 'hyperv', 'hyperv.replica_status', '', now() - make_interval(secs => $2), $3)
			ON CONFLICT (device_id, action, params_hash) DO UPDATE SET taken_at = excluded.taken_at, data = excluded.data`, device, ageSec, data)
	}
	// insOp inserts a replica operation record of this VM. A terminal state carries a settled_at; an open one does not (the table's CHECK).
	insOp := func(device uuid.UUID, peers []uuid.UUID, kind, state string, ageSec float64, detail map[string]any, steps []map[string]any) {
		det, _ := json.Marshal(detail)
		st, _ := json.Marshal(steps)
		settled := "now() - make_interval(secs => $10)"
		if !isTerminalEntry(state) {
			settled = "NULL"
		}
		exec(`INSERT INTO hyperv_operations (id, organization_id, site_id, device_id, peer_device_ids, kind, action, vm_id, vm_name, state,
				created_at, detail, steps, settled_at)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 'vm', $9, now() - make_interval(secs => $10) - interval '1 second', $11, $12, `+settled+`)`,
			uuid.New(), org, site, device, peers, kind, "hyperv."+kind, vm, state, ageSec, det, st)
	}
	readHost := func(device uuid.UUID) replicaHost {
		var h replicaHost
		if err := db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			var e error
			h, e = readReplicaHost(ctx, tx, device)
			return e
		}); err != nil {
			t.Fatal(err)
		}
		return h
	}
	records := func(host, peer uuid.UUID) []replicaRecord {
		var out []replicaRecord
		if err := db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			var e error
			out, e = recentReplicaRecords(ctx, tx, vm, host, peer)
			return e
		}); err != nil {
			t.Fatal(err)
		}
		return out
	}
	newestOp := func(x, y uuid.UUID) time.Duration {
		var d time.Duration
		if err := db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			var e error
			d, e = newestOpAge(ctx, tx, x, y)
			return e
		}); err != nil {
			t.Fatal(err)
		}
		return d
	}

	// --- F1: the switch-over (dev B is the replica, A the primary). A succeeded preparation 2 minutes ago.
	insOp(a, []uuid.UUID{b}, kindReplicaPlanned, StateSucceeded, 120, map[string]any{"mode": modePrepare}, nil)
	if n := newestOp(b, a).Seconds(); n < 100 || n > 200 {
		t.Errorf("newestOpAge of the preparation: %.0fs", n)
	}
	switchErr := func() error {
		h := readHost(a)
		return failoverOrder("switch", records(b, a), a, h.seen(vm), h.AgeTx, h.AgeReal, newestOp(b, a), false)
	}

	// A stale (90s) read that still shows the primary prepared and off: within the five-minute window, but past the one-minute switch window.
	setSnap(a, 90, "primary", "prepared_for_failover", "off")
	if got := conflict(t, switchErr()); got != CodeReplicaStateUnknown {
		t.Errorf("F1: a 90s-old read of a prepared primary should refuse the switch: %s", got)
	}
	// A genuinely fresh (10s) read showing the primary prepared and off: the switch is allowed.
	setSnap(a, 10, "primary", "prepared_for_failover", "off")
	if err := switchErr(); err != nil {
		t.Errorf("F1: a fresh read of a prepared, off primary should allow the switch: %v", err)
	}
	// The preparation was canceled outside EasyRMM (no record, no dropped snapshot): a fresh read now shows the primary live again. Refused.
	setSnap(a, 10, "primary", "replicating", "running")
	if got := conflict(t, switchErr()); got != CodeFailoverNotPrepared {
		t.Errorf("F1: a fresh read of a canceled (live) primary should refuse the switch: %s", got)
	}

	// --- F2: realReplicaPeer names B, so a cancel naming the third host C is a mismatch.
	var realPeer uuid.UUID
	var hasRecord bool
	if err := db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var e error
		realPeer, hasRecord, e = realReplicaPeer(ctx, tx, vm, a)
		return e
	}); err != nil {
		t.Fatal(err)
	}
	if !hasRecord || realPeer != b {
		t.Fatalf("F2: the real replica peer of the VM should be B: %v, %v", realPeer, hasRecord)
	}
	if got := conflict(t, cancelPeerVerdict(realPeer, hasRecord, c, seenVM{}, false)); got != CodeReplicaPeerMismatch {
		t.Errorf("F2: canceling while naming the third host should be a mismatch: %s", got)
	}
	if err := cancelPeerVerdict(realPeer, hasRecord, b, seenVM{}, false); err != nil {
		t.Errorf("F2: canceling while naming the real replica host B should be allowed: %v", err)
	}

	// --- F3: the replica host B switched over (a succeeded reverse 10s ago), but B's stored read is older (60s) and still shows "replica".
	insOp(b, []uuid.UUID{a}, kindReplicaReverse, StateSucceeded, 10, map[string]any{"switchOver": true}, []map[string]any{{"name": "fail_over", "state": "done"}})
	setSnap(b, 60, "replica", "replicating", "off")
	cancelSeen := func() (seenVM, []replicaRecord) {
		h := readHost(b)
		r := records(a, b)
		return staleAgainstRecords(h.seen(vm), h.AgeTx, r), r
	}
	stale, r := cancelSeen()
	if stale.Known {
		t.Error("F3: a 60s read older than a 10s switch-over record should be distrusted")
	}
	if got := conflict(t, failoverOrder(modeCancel, r, a, stale, 0, 0, 0, false)); got != CodeFailoverSwitched {
		t.Errorf("F3: a stale replica read must not authorize a cancel after the switch-over: %s", got)
	}
	// A fresh read of B (5s, newer than the record) is trusted again (the B1 recovery path): the read says it is a replica, so the cancel is allowed.
	setSnap(b, 5, "replica", "replicating", "off")
	fresh, fr := cancelSeen()
	if !fresh.Known {
		t.Error("F3: a read newer than every record should be trusted")
	}
	if err := failoverOrder(modeCancel, fr, a, fresh, 0, 0, 0, false); err != nil {
		t.Errorf("F3: a fresh replica read should allow the cancel (B1): %v", err)
	}
}
