package hyperv

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/cluster"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/migrate"
)

// Pairs (ADR-0115 section 1.2): a move between two hosts is a receive operation on the destination (B) and a send operation on the source
// (A). The console makes both opIds first; each request names the other's as pairOpId and the other host as peerDeviceId. The receive is
// requested first and waits at its await step; the send is accepted only when it binds to that receive. Each record keeps
// {pairOpId, role} in its detail (the receive also what the send must match, bind) and names the other host in peer_device_ids, so the
// server's hold, the audit rows and the reads cover both hosts.
//
// An action is a half when its catalog entry has winmod.Action.Pair; the gate needs nothing else of it. What a kind adds to these checks
// (a move's: the same domain, encryption, open console sessions, replication, the vTPM; checkMove, W3-3b) runs after them, in the same
// transaction.

const (
	// ReceiveMaxAge is how long a receive waits for its send: a send is refused after that, so a forgotten preparation is not moved into later.
	ReceiveMaxAge = 60 * time.Minute
	// PairReadWithin is how recent the read of the receive's journal must be for a send to bind to it.
	PairReadWithin = 2 * time.Minute

	CodeReceiveNotReady = "receive_not_ready"
	CodeReceiveStale    = "receive_stale"
	CodePairMismatch    = "pair_mismatch"

	// AlertMoveUnresolved is raised on both hosts when the server cannot say where a moved VM is (pairs_watch.go).
	AlertMoveUnresolved = "hyperv_move_unresolved"

	// detail keys of a half's record.
	detailPairOpID = "pairOpId"
	detailRole     = "role"
	detailBind     = "bind"
	detailVerdict  = "moveVerdict"
)

// pairDetail is what a half's record keeps in its detail.
type pairDetail struct {
	PairOpID   string            `json:"pairOpId"`
	Role       string            `json:"role"`
	Bind       map[string]string `json:"bind"`
	PairEnding string            `json:"pairEnding"`
	Verdict    string            `json:"moveVerdict"`
	EndSentAt  string            `json:"pairEndSentAt"`
}

// pairOf reads a record's pair detail; ok is false for a record that is no half.
func pairOf(r *Record) (pairDetail, bool) {
	var d pairDetail
	if r == nil || json.Unmarshal(r.Detail, &d) != nil || d.PairOpID == "" || (d.Role != winmod.PairReceive && d.Role != winmod.PairSend) {
		return pairDetail{}, false
	}
	return d, true
}

func mismatch(why string) error {
	return apperr.Conflict(CodePairMismatch, "This does not match the move it names: "+why+" Nothing was started. Start the move again from the virtual machine.")
}

// bindValue is a bound parameter as both halves compare it: a VM ID or a path in any case, without surrounding spaces or a closing slash.
func bindValue(v any) string {
	switch t := v.(type) {
	case nil:
		return ""
	case string:
		return strings.ToLower(strings.TrimRight(strings.TrimSpace(t), `\/`))
	default:
		return strings.ToLower(fmt.Sprint(t))
	}
}

// pairExempt is the record a request does not count as its own conflict: a send's own receive (ADR-0115 section 1.2, "One open operation
// per VM"). It is safe to leave out only because the same CheckOperation binds the send to that receive, or refuses.
func pairExempt(req winmod.OperationRequest) uuid.UUID {
	if req.Action.Pair == nil || req.Action.Pair.Role != winmod.PairSend {
		return uuid.Nil
	}
	id, err := uuid.Parse(str(req.Params, winmod.ParamPairOpID))
	if err != nil {
		return uuid.Nil
	}
	return id
}

// checkPair is the preflight of a half: both hosts locked in one order, the other host in the organization (with the action's permission
// at its site), answering and not busy with anything but this pair, the send bound to its receive, and then the generic preflight.
func (s *Service) checkPair(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	a, dev := req.Action, req.Device
	opID, err := uuid.Parse(str(req.Params, "opId"))
	if err != nil {
		return winmod.OperationCheck{}, apperr.Invalid("params.opId", "Send the operation's ID.")
	}
	pairID, err := uuid.Parse(str(req.Params, winmod.ParamPairOpID))
	if err != nil || pairID == opID {
		return winmod.OperationCheck{}, apperr.Invalid("params.pairOpId", "Send the ID of the move's other half.")
	}
	peer, err := uuid.Parse(str(req.Params, winmod.ParamPeerDeviceID))
	if err != nil {
		return winmod.OperationCheck{}, apperr.Invalid("params.peerDeviceId", "Name the other Hyper-V host.")
	}
	if peer == dev.ID {
		return winmod.OperationCheck{}, apperr.Invalid("params.peerDeviceId", "The other host must be another computer.")
	}
	// Both hosts are locked, in one order, so that two requests that name the same two hosts cannot wait for each other. A release of the
	// receive (op_pair_end) locks its host too, so it and a send that binds to that receive never pass at once.
	first, second := dev.ID, peer
	if peer.String() < dev.ID.String() {
		first, second = peer, dev.ID
	}
	if err := lockHost(ctx, tx, first); err != nil {
		return winmod.OperationCheck{}, err
	}
	if err := lockHost(ctx, tx, second); err != nil {
		return winmod.OperationCheck{}, err
	}
	p, err := s.checkReplicaPeerRecord(ctx, tx, req, peer)
	if err != nil {
		return winmod.OperationCheck{}, err
	}
	// A move of a role names its target node: a node without an agent is never one.
	if isClusterMove(a.Name) {
		if err := requireEnrolled(ctx, tx, peer); err != nil {
			return winmod.OperationCheck{}, err
		}
	}
	if err := s.checkPeerAnswers(ctx, tx, req, peer); err != nil {
		return winmod.OperationCheck{}, err
	}
	detail := map[string]any{detailPairOpID: pairID.String(), detailRole: a.Pair.Role}
	switch a.Pair.Role {
	case winmod.PairReceive:
		// The source must have been read as a Hyper-V host. (For a send, the receive's fresh journal is that proof for the destination: the
		// receive's own start dropped the destination's snapshots, its inventory among them.)
		var hv bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM windows_module_snapshots WHERE device_id = $1 AND action = $2)`, peer, InventoryAction).Scan(&hv); err != nil {
			return winmod.OperationCheck{}, err
		}
		if !hv {
			return winmod.OperationCheck{}, apperr.Conflict("peer_not_hyperv", "The other computer has not been read as a Hyper-V host. Open its Hyper-V page first.")
		}
		// The receive comes first: the send it names does not exist yet, and no record may have its ID.
		var exists bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM hyperv_operations WHERE id = $1)`, pairID).Scan(&exists); err != nil {
			return winmod.OperationCheck{}, err
		}
		if exists {
			return winmod.OperationCheck{}, mismatch("the other half already exists, and the receive is always asked for first.")
		}
		bind := map[string]string{}
		for _, name := range a.Pair.Bind {
			bind[name] = bindValue(req.Params[name])
		}
		detail[detailBind] = bind
	case winmod.PairSend:
		if err := s.bindSend(ctx, tx, req, opID, pairID, peer); err != nil {
			return winmod.OperationCheck{}, err
		}
	}
	if err := s.checkPeerBusy(ctx, tx, req, peer, pairExempt(req)); err != nil {
		return winmod.OperationCheck{}, err
	}
	chk, err := s.checkStart(ctx, tx, req)
	if err != nil {
		return chk, err
	}
	if d, ok := chk.Data.(*opData); ok {
		d.peer = &peerData{peers: []uuid.UUID{peer}, detail: detail, audit: map[string]any{"peer": p.name, "pairOpId": pairID.String(), "role": a.Pair.Role}}
	}
	if isMove(a.Name) {
		if err := s.checkMove(ctx, tx, req, peer, &chk); err != nil {
			return winmod.OperationCheck{}, err
		}
	}
	if isClusterMove(a.Name) {
		if err := s.checkClusterMove(ctx, tx, req, peer, &chk); err != nil {
			return winmod.OperationCheck{}, err
		}
	}
	return chk, nil
}

// bindSend accepts a send only for its own receive: the record pairOpId names exists, is a receive of the partner kind on the send's peer
// that names this device and this send, carries the same bound parameters, is younger than ReceiveMaxAge, and was read within
// PairReadWithin running at its await step. The receive is locked, so a release (op_pair_end) cannot pass at the same time.
func (s *Service) bindSend(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, opID, pairID, peer uuid.UUID) error {
	a, dev := req.Action, req.Device
	recv, err := scanRecord(tx.QueryRow(ctx, `SELECT `+recordColumns+recordFrom+` WHERE o.id = $1 FOR UPDATE OF o`, pairID))
	if errors.Is(err, pgx.ErrNoRows) {
		return mismatch("there is no receive with that ID.")
	}
	if err != nil {
		return err
	}
	pd, ok := pairOf(recv)
	switch {
	case !ok || pd.Role != winmod.PairReceive || recv.Kind != a.Pair.Partner:
		return mismatch("the operation it names is not the receive of this kind of move.")
	case recv.DeviceID != peer || !slices.Contains(recv.PeerDeviceIDs, dev.ID):
		return mismatch("the receive is on another host, or waits for another host.")
	case pd.PairOpID != opID.String():
		return mismatch("the receive waits for another send.")
	}
	for _, name := range a.Pair.Bind {
		if bindValue(req.Params[name]) != pd.Bind[name] {
			return mismatch("the " + name + " is not the receive's.")
		}
	}
	// No other send names it (the receive names exactly one send, and an opId never makes a second job, so this only holds the rule).
	var other bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM hyperv_operations WHERE detail->>'pairOpId' = $1 AND detail->>'role' = 'send' AND id <> $2)`,
		pairID.String(), opID).Scan(&other); err != nil {
		return err
	}
	if other {
		return mismatch("another send already names the receive.")
	}
	var age, seen float64
	if err := tx.QueryRow(ctx, `SELECT extract(epoch FROM now() - created_at), coalesce(extract(epoch FROM now() - last_observed_at), 1e9) FROM hyperv_operations WHERE id = $1`,
		pairID).Scan(&age, &seen); err != nil {
		return err
	}
	if age >= ReceiveMaxAge.Seconds() {
		return apperr.Conflict(CodeReceiveStale, "The destination was prepared more than an hour ago, so this move is not started into it. The destination is released by itself; start the move again.")
	}
	if !recv.Open || recv.State != StateRunning || pd.PairEnding != "" || seen > PairReadWithin.Seconds() || !awaitingNow(recv.Steps) {
		return apperr.Conflict(CodeReceiveNotReady, "The destination is not waiting for the virtual machine yet (or it was not read in the last two minutes). Wait a minute and try again. Nothing was started.")
	}
	return nil
}

// awaitingNow says the journal's current step (the first that is not done or skipped) is an await step that runs.
func awaitingNow(steps json.RawMessage) bool {
	var ss []entryStep
	if json.Unmarshal(steps, &ss) != nil {
		return false
	}
	for _, st := range ss {
		if st.State == "done" || st.State == "skipped" {
			continue
		}
		return st.Await && st.State == "running"
	}
	return false
}

// checkPeerAnswers checks the other host answers: online, with the agent that carries the host side, no armed device change and no restart
// counting down (replica_gate.go's checks, without the read as a Hyper-V host, which checkPair asks of the receive's source only).
func (s *Service) checkPeerAnswers(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, peer uuid.UUID) error {
	if err := s.requireOnline(ctx, tx, peer, codePeerOffline); err != nil {
		return err
	}
	if err := s.requireAgent(ctx, tx, peer); err != nil {
		return err
	}
	if err := s.checkChange(ctx, tx, peer, req); err != nil {
		return err
	}
	return s.restartPending(ctx, tx, peer)
}

// checkPeerBusy refuses while the other host has an operation open that names this VM, a host-wide operation, or its replication setup,
// except the record a half does not count (pairExempt).
func (s *Service) checkPeerBusy(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, peer, except uuid.UUID) error {
	var busy bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM hyperv_operations o
		WHERE o.settled_at IS NULL AND o.id <> $3 AND (o.device_id = $1 OR $1 = ANY (o.peer_device_ids))
		  AND (left(o.kind, 4) = 'host' OR o.kind IN ('replica_configure', 'replica_unconfigure') OR ($2::text <> '' AND lower(o.vm_id) = $2::text)))`,
		peer, strings.ToLower(str(req.Params, "vmId")), except).Scan(&busy); err != nil {
		return err
	}
	if busy {
		return apperr.Conflict("vm_operation_open", "Another Hyper-V operation is still open on this virtual machine (or the other host). Finish, resume or close it first.")
	}
	return nil
}

// checkPairEnd is the gate of op_pair_end: the record is a receive of this host that is still open. The server (the system caller) sends it
// only when the move is judged not moved (the send ended without success and a read of A taken after that lists the VM), or when a move's
// receive is older than ReceiveMaxAge and no send started, so that none can; a person only
// while no send exists for the pair or the send never started. Anything else is the send's to end, and the release waits for its verdict.
func (s *Service) checkPairEnd(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, rec *Record) error {
	pd, ok := pairOf(rec)
	if !ok || pd.Role != winmod.PairReceive || rec.DeviceID != req.Device.ID {
		return apperr.Conflict("not_waiting", "This operation is not the receive half of a move on this host, so there is nothing to release.")
	}
	if !rec.Open {
		return apperr.Conflict("not_waiting", "This receive has ended already, so there is nothing to release.")
	}
	sendID, err := uuid.Parse(pd.PairOpID)
	if err != nil {
		return apperr.Conflict("not_waiting", "This receive names no send.")
	}
	// Read, not locked: the watcher locks a send before its receive, and this request holds the receive already.
	send, err := scanRecord(tx.QueryRow(ctx, `SELECT `+recordColumns+recordFrom+` WHERE o.id = $1`, sendID))
	if errors.Is(err, pgx.ErrNoRows) {
		send, err = nil, nil
	}
	if err != nil {
		return err
	}
	if req.Caller.IsSystem() {
		if (send == nil || send.State == StateNotStarted) && (rec.Kind == migrate.KindReceive || rec.Kind == cluster.KindReceive) {
			var expired bool
			if err := tx.QueryRow(ctx, `SELECT now() - created_at >= make_interval(secs => $2) FROM hyperv_operations WHERE id = $1`,
				rec.ID, ReceiveMaxAge.Seconds()).Scan(&expired); err != nil {
				return err
			}
			if expired {
				return nil
			}
		}
		if send == nil {
			return apperr.Conflict(codeMoveOpen, "There is no send to judge, so the server does not release this host on its own.")
		}
		f, err := s.moveFacts(ctx, tx, send, rec)
		if err != nil {
			return err
		}
		// A node that waits for a role the cluster did not give it holds nothing of the virtual machine: it is released too when the
		// role ended somewhere else than on either node.
		if v := judgeMove(f); v.Verdict != VerdictNotMoved && (!f.Cluster || v.Verdict != VerdictUnresolved || f.B.Listed) {
			return apperr.Conflict(codeMoveOpen, "The move is not known to have failed with the virtual machine still on its source, so this host is not released.")
		}
		return nil
	}
	if send != nil && send.State != StateNotStarted {
		return apperr.Conflict(codeMoveOpen, "The move has started. Cancel it on the source host; the destination is released when the source shows the virtual machine still there.")
	}
	return nil
}

// codeMoveOpen is the gate's refusal of an op_pair_end that is the send's to end.
const codeMoveOpen = "move_started"

// markPairEnding notes, in the request's transaction, that the receive is being released: a send can no longer bind to it, even when the
// host refuses the release (a person who asked to cancel the move did not want it to start).
func markPairEnding(ctx context.Context, tx pgx.Tx, id uuid.UUID, by string) error {
	_, err := tx.Exec(ctx, `UPDATE hyperv_operations SET detail = detail || jsonb_build_object('pairEnding', $2::text) WHERE id = $1`, id, by)
	return err
}
