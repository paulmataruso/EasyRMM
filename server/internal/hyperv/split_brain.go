package hyperv

import (
	"context"
	"slices"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// The split-brain watcher (ADR-0115 section 6.2, W3-7b). After an unplanned failover the old primary (A) can come back with its own copy of
// the VM: Hyper-V starts it again if it was running when A went down, and pauses it only at its first replication cycle (the spike's S9).
// While both copies run, both write, and whatever A's copy writes is lost. The watcher reads both hosts' inventories after every unplanned
// failover that is still watched, and raises hyperv_replica_split_brain (critical) on both hosts when both show the VM live: running, paused,
// or anything but off or saved. It clears when a read taken after it opened shows either copy off, saved or gone. The console's banner offers
// "Turn off the copy on A" (wave 1's vm_turn_off); the watcher itself never sends anything that starts, stops or changes a VM.
//
// A failover stops being watched when A's whole inventory no longer lists the VM (its old copy was removed), when the VM was protected again
// from B (a reverse after it succeeded), when a newer unplanned failover of the VM supersedes it, or after splitBrainWatchFor.
const (
	// AlertSplitBrain is the alert of two live copies of a failed-over VM.
	AlertSplitBrain = "hyperv_replica_split_brain"
	// splitBrainWatchFor is how long after an unplanned failover the old primary's return is watched.
	splitBrainWatchFor = 30 * 24 * time.Hour
	// splitBrainReadMaxAge is how old a read may be for raising the alert.
	splitBrainReadMaxAge = 15 * time.Minute
	// splitBrainReadEvery bounds the inventory reads the watcher asks of a host that answers: often while A may be running a second copy.
	splitBrainReadEvery = 2 * time.Minute
	// detailSplitBrainDone marks a failover that is no longer watched.
	detailSplitBrainDone = "splitBrainDone"
)

// live says an inventory state is a copy that runs or can go on running without a start: anything but off or saved.
func live(state string) bool {
	switch state {
	case "", "off", "saved", "off_critical", "saved_critical", "fast_saved", "fast_saved_critical", "hibernated":
		return false
	}
	return true
}

// splitFacts is what the watcher reads for one failover: B (the record's host) and A (its peer).
type splitFacts struct {
	A, B      inventorySight
	Open      bool      // an alert of this failover is open
	OpenedAt  time.Time // when it opened
	Protected bool      // a reverse of the VM from B succeeded after the failover
	Newer     bool      // a newer unplanned failover of the VM on B
	AOnline   bool
	BOnline   bool
	Created   time.Time
	Now       time.Time
}

// splitVerdict is the judgement of one failover.
type splitVerdict struct {
	Raise, Clear, Done bool
	ReadA, ReadB       bool
}

// judgeSplit is the verdict table. It is pure: every row is a unit test.
func judgeSplit(f splitFacts) splitVerdict {
	var v splitVerdict
	after := func(s inventorySight, t time.Time) bool { return s.Fresh && s.Taken.After(t) }
	gone := func(s inventorySight) bool { return !s.Listed && s.Whole }
	recent := func(s inventorySight) bool { return after(s, f.Created) && f.Now.Sub(s.Taken) <= splitBrainReadMaxAge }
	if f.Open {
		// Cleared by a read taken after the alert opened that shows either copy not live.
		if (after(f.A, f.OpenedAt) && !live(f.A.State)) || (after(f.B, f.OpenedAt) && !live(f.B.State)) {
			v.Clear = true
		}
	}
	switch {
	case f.Protected || f.Newer:
		v.Done = true
	case after(f.A, f.Created) && gone(f.A):
		v.Done = true
	case f.Now.Sub(f.Created) > splitBrainWatchFor:
		v.Done = true
	}
	if v.Done {
		// A finished watch leaves no alert open: a person protected the VM again or removed the old copy, or another failover took over.
		v.Clear = f.Open
		return v
	}
	if !f.Open && recent(f.A) && recent(f.B) && f.A.Listed && f.B.Listed && live(f.A.State) && live(f.B.State) {
		v.Raise = true
	}
	// Reads are asked only of hosts that answer. A first: it is the one that may come back; B only once A shows its copy live, or while the
	// alert is open (to see either copy stop).
	stale := func(s inventorySight) bool {
		return !after(s, f.Now.Add(-splitBrainReadEvery)) || !s.Taken.After(f.Created)
	}
	v.ReadA = f.AOnline && stale(f.A)
	v.ReadB = f.BOnline && stale(f.B) && (f.Open || (f.A.Listed && after(f.A, f.Created) && live(f.A.State)))
	return v
}

// judgeSplitBrains runs the watcher's pass over every unplanned failover still watched.
func (s *Service) judgeSplitBrains(ctx context.Context) error {
	var reads []uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		reads = nil
		recs, err := scanRecords(tx.Query(ctx, `SELECT `+recordColumns+recordFrom+`
			WHERE o.kind = $1 AND o.state NOT IN ('not_started', 'rolled_back', 'recorded', 'sent') AND NOT (o.detail ? $2)
			  AND o.vm_id IS NOT NULL AND cardinality(o.peer_device_ids) > 0
			ORDER BY o.created_at FOR UPDATE OF o`, kindReplicaUnplanned, detailSplitBrainDone))
		if err != nil {
			return err
		}
		for _, r := range recs {
			f, err := s.splitFacts(ctx, tx, r)
			if err != nil {
				return err
			}
			v := judgeSplit(f)
			if v.ReadA && !slices.Contains(reads, r.PeerDeviceIDs[0]) {
				reads = append(reads, r.PeerDeviceIDs[0])
			}
			if v.ReadB && !slices.Contains(reads, r.DeviceID) {
				reads = append(reads, r.DeviceID)
			}
			if err := s.applySplit(ctx, tx, r, f, v); err != nil {
				return err
			}
		}
		// A read asked within the cadence is not asked again.
		kept := reads[:0]
		for _, h := range reads {
			var recent bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM job_runs r JOIN jobs j ON j.id = r.job_id
				WHERE r.device_id = $1 AND j.kind = 'winmod' AND j.winmod->>'action' = $2 AND r.created_at > now() - make_interval(secs => $3))`,
				h, InventoryAction, splitBrainReadEvery.Seconds()).Scan(&recent); err != nil {
				return err
			}
			if !recent {
				kept = append(kept, h)
			}
		}
		reads = kept
		return nil
	})
	if err != nil || s.start == nil {
		return err
	}
	for _, d := range reads {
		if err := s.start(ctx, system(), d, InventoryAction, nil); err != nil {
			s.log.Debug("hyperv: the inventory the split-brain watcher needs was not asked for", "device", d, "error", err)
		}
	}
	return nil
}

// splitFacts reads what the verdict needs for one failover.
func (s *Service) splitFacts(ctx context.Context, tx pgx.Tx, r *Record) (splitFacts, error) {
	vm := *r.VMID
	a := r.PeerDeviceIDs[0]
	f := splitFacts{Created: r.CreatedAt, Now: s.now()}
	invA, err := readInventory(ctx, tx, a, splitBrainWatchFor)
	if err != nil {
		return f, err
	}
	invB, err := readInventory(ctx, tx, r.DeviceID, splitBrainWatchFor)
	if err != nil {
		return f, err
	}
	f.A, f.B = invA.of(vm), invB.of(vm)
	var opened *time.Time
	if err := tx.QueryRow(ctx, `SELECT min(opened_at) FROM alerts WHERE kind = $1 AND subject = $2 AND status <> 'resolved'`, AlertSplitBrain, r.ID.String()).Scan(&opened); err != nil {
		return f, err
	}
	if opened != nil {
		f.Open, f.OpenedAt = true, *opened
	}
	if err := tx.QueryRow(ctx, `SELECT
			EXISTS (SELECT 1 FROM hyperv_operations WHERE device_id = $1 AND lower(vm_id) = lower($2) AND kind = 'replica_reverse' AND state = 'succeeded' AND created_at > $3),
			EXISTS (SELECT 1 FROM hyperv_operations WHERE device_id = $1 AND lower(vm_id) = lower($2) AND kind = $4 AND id <> $5 AND created_at > $3
				AND state NOT IN ('not_started', 'rolled_back'))`,
		r.DeviceID, vm, r.CreatedAt, kindReplicaUnplanned, r.ID).Scan(&f.Protected, &f.Newer); err != nil {
		return f, err
	}
	since := s.now().Add(-OnlineWithin)
	if err := tx.QueryRow(ctx, `SELECT coalesce(bool_or(id = $1 AND agent_last_seen_at > $3::timestamptz), false), coalesce(bool_or(id = $2 AND agent_last_seen_at > $3::timestamptz), false)
		FROM devices WHERE id IN ($1, $2)`, a, r.DeviceID, since).Scan(&f.AOnline, &f.BOnline); err != nil {
		return f, err
	}
	return f, nil
}

// applySplit acts on a verdict: it raises or clears the alert on both hosts, audits each change on both, and marks a failover no longer watched.
func (s *Service) applySplit(ctx context.Context, tx pgx.Tx, r *Record, f splitFacts, v splitVerdict) error {
	a := r.PeerDeviceIDs[0]
	var aName string
	if err := tx.QueryRow(ctx, `SELECT name FROM devices WHERE id = $1`, a).Scan(&aName); err != nil {
		return err
	}
	if v.Clear {
		if err := s.resolveAlerts(ctx, tx, r, AlertSplitBrain); err != nil {
			return err
		}
		if err := s.auditOp(ctx, tx, audit.SystemActor("hyperv"), "hyperv.replica_split_brain_cleared", r, map[string]any{"oldPrimary": aName,
			"oldPrimaryCopy": stateText(f.A), "failedOverCopy": stateText(f.B)}); err != nil {
			return err
		}
	}
	if v.Done {
		_, err := tx.Exec(ctx, `UPDATE hyperv_operations SET detail = detail || jsonb_build_object($2::text, $3::text) WHERE id = $1`,
			r.ID, detailSplitBrainDone, s.now().UTC().Format(time.RFC3339))
		return err
	}
	if !v.Raise {
		return nil
	}
	label := r.Kind
	if r.VMName != nil && *r.VMName != "" {
		label = *r.VMName
	}
	text := "Two copies of " + label + " are live: the old copy on " + aName + " is " + stateText(f.A) + ", and the failed-over copy on " + r.DeviceName +
		" is " + stateText(f.B) + ". Whatever the old copy writes is lost. Turn off the copy on " + aName + " now, then remove it before you protect the virtual machine again."
	raised := false
	for _, host := range []uuid.UUID{r.DeviceID, a} {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, "hyperv-alert:"+host.String()+":"+r.ID.String()); err != nil {
			return err
		}
		tag, err := tx.Exec(ctx, `INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at)
			SELECT NULL, $1, 'Hyper-V split brain', $2, NULL, 0, 'critical', $3, $4, left($5, 500), 0, 0, now()
			WHERE NOT EXISTS (SELECT 1 FROM alerts WHERE device_id = $1 AND kind = $2 AND subject = $3 AND status <> 'resolved')`,
			host, AlertSplitBrain, r.ID.String(), truncate(label, 200), text)
		if err != nil {
			return err
		}
		raised = raised || tag.RowsAffected() > 0
	}
	if !raised {
		return nil
	}
	return s.auditOp(ctx, tx, audit.SystemActor("hyperv"), "hyperv.replica_split_brain", r, map[string]any{"oldPrimary": aName,
		"oldPrimaryCopy": stateText(f.A), "failedOverCopy": stateText(f.B)})
}

// stateText is a VM's state as a read showed it, in words.
func stateText(s inventorySight) string {
	switch {
	case !s.Listed:
		return "not listed"
	case s.State == "":
		return "in an unknown state"
	}
	return s.State
}
