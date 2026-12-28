package hyperv

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/cluster"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/migrate"
)

// The server's verdict on a move (ADR-0115 section 1.2), from both journals and fresh reads of both hosts, never from a record alone:
//
//	moved       the send succeeded and the receive succeeded (B's journal saw the VM registered there);
//	not_moved   the send ended without success, the receive did not succeed, and a read of A taken after the send settled lists the VM;
//	unresolved  the send settled and neither of those holds;
//	pending     the send is open, the receive still waits after a successful send, or A has not been read since the send settled.
//
// The watcher judges every settled send once (judgeMoves). moved carries the guest link from A to B; not_moved releases B's receive
// (op_pair_end, as the system); unresolved raises hyperv_move_unresolved on both hosts, critical when fresh reads show the VM running on
// neither. A person resolves that alert after looking at both hosts.
const (
	VerdictPending    = "pending"
	VerdictMoved      = "moved"
	VerdictNotMoved   = "not_moved"
	VerdictUnresolved = "unresolved"

	// pairEndResend is how long the server waits for a release it sent before it sends it again.
	pairEndResend = 10 * time.Minute
	// moveReadEvery bounds the reads of a host the verdict asks for.
	moveReadEvery = 10 * time.Minute
	// moveJudgeWithin is how far back the watcher looks for sends to judge.
	moveJudgeWithin = 30 * 24 * time.Hour
)

// hostSight is what one host's latest inventory says of the VM. Fresh: the read was taken after the send settled. Whole: the list was
// not cut. A VM a cut list does not show is not known to be absent.
type hostSight struct {
	Fresh   bool
	Whole   bool
	Listed  bool
	Running bool
}

// knownNotRunning says the read shows the VM not running there: listed and stopped, or absent from a whole list.
func (h hostSight) knownNotRunning() bool {
	return h.Fresh && ((h.Listed && !h.Running) || (!h.Listed && h.Whole))
}

func (h hostSight) text(host string) string {
	switch {
	case !h.Fresh:
		return host + " has not been read since"
	case h.Listed && h.Running:
		return host + " shows it running"
	case h.Listed:
		return host + " shows it, not running"
	case h.Whole:
		return host + " does not show it"
	}
	return host + " has more virtual machines than its list holds, and the list does not show it"
}

// moveFacts is what the verdict reads.
type moveFacts struct {
	// Cluster is a move of a clustered role: exactly one node has the virtual machine registered, so fresh reads of both nodes decide
	// however the two records ended.
	Cluster   bool
	SendOpen  bool
	SendState string
	RecvOpen  bool
	RecvState string
	A, B      hostSight
}

// verdict is the judgement of a move, and what it still needs.
type verdict struct {
	Verdict  string
	Critical bool
	ReadA    bool
	ReadB    bool
}

// judgeMove is the verdict table. It is pure: every row is a unit test.
func judgeMove(f moveFacts) verdict {
	if f.SendOpen {
		return verdict{Verdict: VerdictPending}
	}
	unresolved := func() verdict {
		return verdict{Verdict: VerdictUnresolved, Critical: f.A.knownNotRunning() && f.B.knownNotRunning(), ReadA: !f.A.Fresh, ReadB: !f.B.Fresh}
	}
	if f.Cluster && f.SendState == StateSucceeded && f.RecvState != StateSucceeded && !f.RecvOpen {
		return judgeRole(f, unresolved)
	}
	if f.SendState == StateSucceeded {
		switch {
		case f.RecvState == StateSucceeded:
			return verdict{Verdict: VerdictMoved}
		case f.RecvOpen:
			return verdict{Verdict: VerdictPending}
		}
		return unresolved()
	}
	// The send of a role's move ended without success, or the receive did not see it: where the role is decides. A quick migration that
	// failed after the handover leaves the role on B, offline, and B's receive may have counted it arrived.
	if f.Cluster {
		return judgeRole(f, unresolved)
	}
	// The send ended without success. A receive that succeeded saw the VM arrive on B all the same: where it is now is for a person.
	if f.RecvState == StateSucceeded {
		return unresolved()
	}
	if !f.A.Fresh {
		return verdict{Verdict: VerdictPending, ReadA: true}
	}
	if f.A.Listed {
		return verdict{Verdict: VerdictNotMoved}
	}
	return unresolved()
}

// judgeRole is the verdict of a role's move from the fresh reads of both nodes.
func judgeRole(f moveFacts, unresolved func() verdict) verdict {
	if !f.A.Fresh || !f.B.Fresh {
		return verdict{Verdict: VerdictPending, ReadA: !f.A.Fresh, ReadB: !f.B.Fresh}
	}
	switch {
	case f.B.Listed && !f.A.Listed:
		return verdict{Verdict: VerdictMoved}
	case f.A.Listed && !f.B.Listed:
		return verdict{Verdict: VerdictNotMoved}
	}
	return unresolved()
}

// sightOf reads a host's latest inventory for the VM; fresh only when it was taken after since.
func sightOf(ctx context.Context, tx pgx.Tx, host uuid.UUID, vm string, since *time.Time) (hostSight, error) {
	var taken time.Time
	var data []byte
	err := tx.QueryRow(ctx, `SELECT taken_at, data FROM windows_module_snapshots WHERE device_id = $1 AND action = $2 AND params_hash = ''`, host, InventoryAction).Scan(&taken, &data)
	if errors.Is(err, pgx.ErrNoRows) {
		return hostSight{}, nil
	}
	if err != nil {
		return hostSight{}, err
	}
	if since == nil || !taken.After(*since) {
		return hostSight{}, nil
	}
	var inv struct {
		Truncated bool `json:"truncated"`
		VMs       []struct {
			ID    string `json:"id"`
			State string `json:"state"`
		} `json:"vms"`
	}
	if json.Unmarshal(data, &inv) != nil {
		return hostSight{}, nil //nolint:nilerr // a read that cannot be parsed proves nothing: the host counts as not read since
	}
	h := hostSight{Fresh: true, Whole: !inv.Truncated}
	for _, v := range inv.VMs {
		if strings.EqualFold(strings.Trim(v.ID, "{}"), strings.Trim(vm, "{}")) {
			h.Listed, h.Running = true, strings.EqualFold(v.State, "running")
		}
	}
	return h, nil
}

// moveFacts reads the facts of a pair: the two records and the two hosts' latest inventories, fresh only when taken after the send settled.
func (s *Service) moveFacts(ctx context.Context, tx pgx.Tx, send, recv *Record) (moveFacts, error) {
	f := moveFacts{Cluster: send.Kind == cluster.KindMove, SendOpen: send.Open, SendState: send.State, RecvOpen: recv != nil && recv.Open}
	if recv != nil {
		f.RecvState = recv.State
	}
	vm := ""
	if send.VMID != nil {
		vm = *send.VMID
	}
	if send.Open || vm == "" {
		return f, nil
	}
	var err error
	if f.A, err = sightOf(ctx, tx, send.DeviceID, vm, send.SettledAt); err != nil {
		return f, err
	}
	if len(send.PeerDeviceIDs) > 0 {
		if f.B, err = sightOf(ctx, tx, send.PeerDeviceIDs[0], vm, send.SettledAt); err != nil {
			return f, err
		}
	}
	return f, nil
}

// judgeMoves is the watcher's pass over moves: it judges each settled send that has no verdict yet, acts on the verdict, sends the release
// of a receive whose move did not happen or whose send never started within ReceiveMaxAge (again after pairEndResend while the receive
// stays open), re-judges the severity of the open
// unresolved alerts, and asks for the reads the verdicts need.
func (s *Service) judgeMoves(ctx context.Context) error {
	type release struct {
		host, id uuid.UUID
		epoch    int
	}
	var reads []uuid.UUID
	var releases []release
	ask := func(ctx context.Context, tx pgx.Tx, host uuid.UUID) error {
		if slices.Contains(reads, host) {
			return nil
		}
		var recent bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM job_runs r JOIN jobs j ON j.id = r.job_id
			WHERE r.device_id = $1 AND j.kind = 'winmod' AND j.winmod->>'action' = $2 AND r.created_at > now() - make_interval(secs => $3))`,
			host, InventoryAction, moveReadEvery.Seconds()).Scan(&recent); err != nil {
			return err
		}
		if !recent {
			reads = append(reads, host)
		}
		return nil
	}
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		reads, releases = nil, nil
		sends, err := scanRecords(tx.Query(ctx, `SELECT `+recordColumns+recordFrom+`
			WHERE o.detail->>'role' = 'send' AND o.settled_at IS NOT NULL AND NOT (o.detail ? 'moveVerdict') AND o.created_at > now() - make_interval(secs => $1)
			ORDER BY o.created_at FOR UPDATE OF o`, moveJudgeWithin.Seconds()))
		if err != nil {
			return err
		}
		for _, send := range sends {
			pd, _ := pairOf(send)
			recv, err := pairRecord(ctx, tx, pd.PairOpID)
			if err != nil {
				return err
			}
			f, err := s.moveFacts(ctx, tx, send, recv)
			if err != nil {
				return err
			}
			v := judgeMove(f)
			if v.ReadA {
				if err := ask(ctx, tx, send.DeviceID); err != nil {
					return err
				}
			}
			if v.ReadB && len(send.PeerDeviceIDs) > 0 {
				if err := ask(ctx, tx, send.PeerDeviceIDs[0]); err != nil {
					return err
				}
			}
			if v.Verdict == VerdictPending {
				continue
			}
			if err := s.recordVerdict(ctx, tx, send, recv, f, v); err != nil {
				return err
			}
		}
		// The receives whose move did not happen and that still wait: released by the server.
		rows, err := tx.Query(ctx, `SELECT o.device_id, o.id, o.epoch FROM hyperv_operations o JOIN hyperv_operations snd ON snd.id::text = o.detail->>'pairOpId'
			WHERE o.detail->>'role' = 'receive' AND o.settled_at IS NULL
			  AND (snd.detail->>'moveVerdict' = $1 OR (o.kind = $3 AND snd.detail->>'moveVerdict' = $4))
			  AND coalesce((o.detail->>'pairEndSentAt')::timestamptz, 'epoch') < now() - make_interval(secs => $2)`, VerdictNotMoved, pairEndResend.Seconds(), cluster.KindReceive, VerdictUnresolved)
		if err != nil {
			return err
		}
		for rows.Next() {
			var r release
			if err := rows.Scan(&r.host, &r.id, &r.epoch); err != nil {
				rows.Close()
				return err
			}
			releases = append(releases, r)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		// The receives whose send never started and, older than ReceiveMaxAge, can no longer start: released as Cancel the move does.
		rows, err = tx.Query(ctx, `SELECT o.device_id, o.id, o.epoch FROM hyperv_operations o
			WHERE o.detail->>'role' = 'receive' AND o.kind IN ($1, $2) AND o.settled_at IS NULL AND o.state IN ($3, $4)
			  AND o.created_at <= now() - make_interval(secs => $5)
			  AND NOT EXISTS (SELECT 1 FROM hyperv_operations snd WHERE snd.id::text = o.detail->>'pairOpId' AND snd.state <> $6)
			  AND coalesce((o.detail->>'pairEndSentAt')::timestamptz, 'epoch') < now() - make_interval(secs => $7)`,
			migrate.KindReceive, cluster.KindReceive, StateRunning, StateInterrupted, ReceiveMaxAge.Seconds(), StateNotStarted, pairEndResend.Seconds())
		if err != nil {
			return err
		}
		for rows.Next() {
			var r release
			if err := rows.Scan(&r.host, &r.id, &r.epoch); err != nil {
				rows.Close()
				return err
			}
			releases = append(releases, r)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		return s.reassessMoveAlerts(ctx, tx, ask)
	})
	if err != nil || s.start == nil {
		return err
	}
	for _, r := range releases {
		p := raw(map[string]any{"opId": r.id.String(), "epoch": r.epoch})
		if err := s.start(ctx, system(), r.host, PairEndAction, p); err != nil {
			s.log.Debug("hyperv: the release of a receive was not started", "operation", r.id, "error", err)
			continue
		}
		if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			_, err := tx.Exec(ctx, `UPDATE hyperv_operations SET detail = detail || jsonb_build_object('pairEndSentAt', $2::text) WHERE id = $1`, r.id, s.now().UTC().Format(time.RFC3339))
			return err
		}); err != nil {
			return err
		}
	}
	for _, d := range reads {
		if err := s.start(ctx, system(), d, InventoryAction, nil); err != nil {
			s.log.Debug("hyperv: the inventory a move's verdict needs was not asked for", "device", d, "error", err)
		}
	}
	return nil
}

// PairEndAction is the release of a receive (ADR-0115 section 1.2).
const PairEndAction = "hyperv.op_pair_end"

// pairRecord reads and locks the record a half names; nil when there is none.
func pairRecord(ctx context.Context, tx pgx.Tx, id string) (*Record, error) {
	u, err := uuid.Parse(id)
	if err != nil {
		return nil, nil //nolint:nilerr // a half that names no valid ID has no partner
	}
	return loadForUpdate(ctx, tx, u)
}

// readRecord reads the record with that ID, without a lock; nil when there is none.
func readRecord(ctx context.Context, tx pgx.Tx, id string) (*Record, error) {
	u, err := uuid.Parse(id)
	if err != nil {
		return nil, nil //nolint:nilerr // an item that names no valid ID is no half
	}
	r, err := scanRecord(tx.QueryRow(ctx, `SELECT `+recordColumns+recordFrom+` WHERE o.id = $1`, u))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	return r, err
}

func scanRecords(rows pgx.Rows, err error) ([]*Record, error) {
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []*Record
	for rows.Next() {
		r, err := scanRecord(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// recordVerdict writes the verdict into both records, audits it on both hosts, and acts on it in the same transaction: the guest link
// moves with a moved VM, and an unresolved move raises its alert on both hosts.
func (s *Service) recordVerdict(ctx context.Context, tx pgx.Tx, send, recv *Record, f moveFacts, v verdict) error {
	note := raw(map[string]any{detailVerdict: v.Verdict, "moveJudgedAt": s.now().UTC().Format(time.RFC3339)})
	ids := []uuid.UUID{send.ID}
	if recv != nil {
		ids = append(ids, recv.ID)
	}
	if _, err := tx.Exec(ctx, `UPDATE hyperv_operations SET detail = detail || $2::jsonb WHERE id = ANY ($1)`, ids, note); err != nil {
		return err
	}
	details := map[string]any{"verdict": v.Verdict, "send": send.State, "a": f.A.text("the source"), "b": f.B.text("the destination")}
	if recv != nil {
		details["receive"] = recv.State
		details["receiveOperation"] = recv.ID.String()
	}
	if err := s.auditOp(ctx, tx, audit.SystemActor("hyperv"), "hyperv.move_"+v.Verdict, send, details); err != nil {
		return err
	}
	switch v.Verdict {
	case VerdictMoved:
		return s.carryGuestLink(ctx, tx, send)
	case VerdictUnresolved:
		return s.raiseMoveUnresolved(ctx, tx, send, f, v.Critical)
	}
	return nil
}

// moveText is what the unresolved alert says: what each host last showed.
func moveText(send *Record, f moveFacts) string {
	label := send.Kind
	if send.VMName != nil && *send.VMName != "" {
		label = *send.VMName
	}
	return "The move of " + label + " did not end clearly, so EasyRMM cannot say which host has it: " + f.A.text("the source") + "; " +
		f.B.text("the destination") + ". Look at both hosts before you start, move or delete it."
}

// raiseMoveUnresolved opens hyperv_move_unresolved on both hosts of the move, one per host and move (its subject is the send's ID). The
// alerts index does not cover this kind (no migration, ADR-0115 point 10), so the insert is serialized and only made when none is open.
func (s *Service) raiseMoveUnresolved(ctx context.Context, tx pgx.Tx, send *Record, f moveFacts, critical bool) error {
	severity := "warning"
	if critical {
		severity = "critical"
	}
	label := send.Kind
	if send.VMName != nil && *send.VMName != "" {
		label = *send.VMName
	}
	for _, host := range append([]uuid.UUID{send.DeviceID}, send.PeerDeviceIDs...) {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, "hyperv-alert:"+host.String()+":"+send.ID.String()); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at)
			SELECT NULL, $1, 'Hyper-V move unresolved', $2, NULL, 0, $3, $4, $5, left($6, 500), 0, 0, now()
			WHERE NOT EXISTS (SELECT 1 FROM alerts WHERE device_id = $1 AND kind = $2 AND subject = $4 AND status <> 'resolved')`,
			host, AlertMoveUnresolved, severity, send.ID.String(), truncate(label, 200), moveText(send, f)); err != nil {
			return err
		}
	}
	return nil
}

// reassessMoveAlerts judges again the severity of the open unresolved alerts from the latest reads (critical when both show the VM running
// nowhere) and asks for a read of a host that has not been read since the send settled.
func (s *Service) reassessMoveAlerts(ctx context.Context, tx pgx.Tx, ask func(context.Context, pgx.Tx, uuid.UUID) error) error {
	sends, err := scanRecords(tx.Query(ctx, `SELECT `+recordColumns+recordFrom+` WHERE o.id::text IN (SELECT subject FROM alerts WHERE kind = $1 AND status <> 'resolved')
		ORDER BY o.created_at FOR UPDATE OF o`, AlertMoveUnresolved))
	if err != nil {
		return err
	}
	for _, send := range sends {
		pd, _ := pairOf(send)
		recv, err := pairRecord(ctx, tx, pd.PairOpID)
		if err != nil {
			return err
		}
		f, err := s.moveFacts(ctx, tx, send, recv)
		if err != nil {
			return err
		}
		severity := "warning"
		if f.A.knownNotRunning() && f.B.knownNotRunning() {
			severity = "critical"
		}
		if _, err := tx.Exec(ctx, `UPDATE alerts SET severity = $3, detail = left($4, 500) WHERE kind = $1 AND subject = $2 AND status <> 'resolved' AND (severity <> $3 OR detail <> left($4, 500))`,
			AlertMoveUnresolved, send.ID.String(), severity, moveText(send, f)); err != nil {
			return err
		}
		hosts := append([]uuid.UUID{send.DeviceID}, send.PeerDeviceIDs...)
		for i, h := range []hostSight{f.A, f.B} {
			if !h.Fresh && i < len(hosts) {
				if err := ask(ctx, tx, hosts[i]); err != nil {
					return err
				}
			}
		}
	}
	return nil
}

// carryGuestLink moves the VM's guest link (its hyperv_guests row) from A to B after a move, keeping the linked computer, the link's basis,
// the decision and the computers a person refused, so a linked guest stays linked. A row B already links is kept (its refusals gain A's).
// A's row goes: the VM is no longer there.
func (s *Service) carryGuestLink(ctx context.Context, tx pgx.Tx, send *Record) error {
	if send.VMID == nil || len(send.PeerDeviceIDs) == 0 {
		return nil
	}
	vm := normID(*send.VMID)
	a, b := send.DeviceID, send.PeerDeviceIDs[0]
	old, err := scanGuest(tx.QueryRow(ctx, `SELECT `+guestColumns+` FROM hyperv_guests g WHERE g.host_device_id = $1 AND g.vm_id = $2 FOR UPDATE`, a, vm))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM hyperv_guests WHERE host_device_id = $1 AND vm_id = $2`, a, vm); err != nil {
		return err
	}
	var bSite uuid.UUID
	if err := tx.QueryRow(ctx, `SELECT site_id FROM devices WHERE id = $1`, b).Scan(&bSite); err != nil {
		return err
	}
	cur, err := scanGuest(tx.QueryRow(ctx, `SELECT `+guestColumns+` FROM hyperv_guests g WHERE g.host_device_id = $1 AND g.vm_id = $2 FOR UPDATE`, b, vm))
	exists := err == nil
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return err
	}
	row := *old
	row.Host, row.Site = b, bSite
	if exists {
		row = *cur
		if cur.State != LinkLinked && old.State == LinkLinked {
			row.Guest, row.State, row.Basis, row.DecidedBy, row.DecidedAt = old.Guest, old.State, old.Basis, old.DecidedBy, old.DecidedAt
		}
		for _, id := range old.Refused {
			if !slices.Contains(row.Refused, id) {
				row.Refused = append(row.Refused, id)
			}
		}
	}
	if row.State != LinkLinked {
		row.Guest, row.Basis = nil, ""
	}
	if err := writeGuest(ctx, tx, row, exists); err != nil {
		return err
	}
	if old.State != LinkLinked || old.Guest == nil {
		return nil
	}
	return s.auditOp(ctx, tx, audit.SystemActor("hyperv"), "hyperv.guest_link_moved", send, map[string]any{"guest": old.Guest.String(), "vmId": vm})
}

// pairLeftoversStale refuses a deletion of a pair's leftovers until both hosts were read after both halves settled (ADR-0115 section 1.5):
// right after a move, one host's inventory may not show the VM yet. items is leftovers_delete's "<opId>:<outputIndex>,..." list.
func (s *Service) pairLeftoversStale(ctx context.Context, items string) ([]string, error) {
	var stale []string
	seen := map[string]bool{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		for _, item := range strings.Split(items, ",") {
			op, _, _ := strings.Cut(item, ":")
			if seen[op] {
				continue
			}
			seen[op] = true
			half, err := readRecord(ctx, tx, op)
			if err != nil {
				return err
			}
			pd, ok := pairOf(half)
			if !ok {
				continue
			}
			other, err := readRecord(ctx, tx, pd.PairOpID)
			if err != nil {
				return err
			}
			if why, hosts := pairReadAfter(ctx, tx, half, other); why != "" {
				stale = append(stale, why)
				s.wantRead(hosts...)
			}
		}
		return nil
	})
	return stale, err
}

// pairWaiting are the pair halves on the device whose leftovers cannot be deleted yet (pairReadAfter), for the list of
// leftovers to say so. It asks for the reads they wait for. A journal entry older than 31 days is no longer listed.
func (s *Service) pairWaiting(ctx context.Context, device uuid.UUID) ([]string, error) {
	var out []string
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		halves, err := scanRecords(tx.Query(ctx, `SELECT `+recordColumns+recordFrom+` WHERE o.device_id = $1 AND o.detail ? 'pairOpId'
			AND (o.settled_at IS NULL OR o.settled_at > now() - interval '31 days') ORDER BY o.created_at DESC LIMIT 200`, device))
		if err != nil {
			return err
		}
		for _, half := range halves {
			pd, _ := pairOf(half)
			other, err := readRecord(ctx, tx, pd.PairOpID)
			if err != nil {
				return err
			}
			if why, hosts := pairReadAfter(ctx, tx, half, other); why != "" {
				out = append(out, half.ID.String())
				s.wantRead(hosts...)
			}
		}
		return nil
	})
	return out, err
}

// pairReadAfter says why a pair's hosts were not both read after both halves settled, or "", and which host is to be
// read for it.
func pairReadAfter(ctx context.Context, tx pgx.Tx, half, other *Record) (string, []uuid.UUID) {
	if half.SettledAt == nil || (other != nil && other.SettledAt == nil) {
		return "the move of " + vmLabel(half) + " has not ended on both hosts", nil
	}
	last := *half.SettledAt
	if other != nil && other.SettledAt.After(last) {
		last = *other.SettledAt
	}
	var why string
	var unread []uuid.UUID
	for _, host := range append([]uuid.UUID{half.DeviceID}, half.PeerDeviceIDs...) {
		var taken time.Time
		var name string
		err := tx.QueryRow(ctx, `SELECT d.name, coalesce(s.taken_at, 'epoch') FROM devices d
			LEFT JOIN windows_module_snapshots s ON s.device_id = d.id AND s.action = $2 AND s.params_hash = '' WHERE d.id = $1`, host, InventoryAction).Scan(&name, &taken)
		if err != nil || !taken.After(last) {
			if name == "" {
				name = "a host of the move"
			}
			why = name + " has not been read since the move of " + vmLabel(half) + " ended"
			unread = append(unread, host)
		}
	}
	return why, unread
}

func vmLabel(r *Record) string {
	if r.VMName != nil && *r.VMName != "" {
		return *r.VMName
	}
	return r.Kind
}

// moveKindsSQL is the filter of the records whose VM IDs the server lists for 30 days (ADR-0115 section 1.5): every move, export, import
// and Replica record, and every half of a pair, settled or not.
const moveKindsSQL = `(kind IN ('storage_move', 'write', 'import', 'import_copy', 'check') OR kind LIKE 'replica\_%' OR kind LIKE 'migrate\_%' OR kind LIKE 'cluster\_%' OR detail ? 'pairOpId')`

// recentMoveIDs is the VM IDs of the organization's move records of the last 30 days.
func recentMoveIDs(ctx context.Context, tx pgx.Tx, org uuid.UUID) ([]string, error) {
	rows, err := tx.Query(ctx, `SELECT DISTINCT lower(vm_id) FROM hyperv_operations WHERE organization_id = $1 AND vm_id IS NOT NULL AND vm_id <> ''
		AND created_at > now() - interval '30 days' AND `+moveKindsSQL, org)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out = append(out, strings.Trim(id, "{}"))
	}
	return out, rows.Err()
}
