package jobs

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The F1 two-phase switch-over (ADR-0117). A planned Hyper-V Replica switch-over (hyperv.replica_reverse with switchOver)
// raises the virtual machine on the replica host, and is only safe if the PRIMARY (the source host) really is prepared for
// failover and off at that instant. The switch-over's preflight (hyperv.switchOrder) already judges that, but from the
// STORED replica_status snapshot, which until now was only ever produced by a UI-triggered read up to SwitchSeenMaxAge (60s)
// old. So the server takes its OWN fresh read of the primary first, on the operator's critical path, and refuses the
// switch-over unless that read settles. The switch-over's own preflight then judges the fresh, server-ingested snapshot:
// the server never relies on a client-triggered read, and never falls through to a stale one.
//
// This is the bounded exception to ADR-0099 the ADR documents: the server already may dispatch a read (opwatch does), but
// here one read is on the operator's critical path and the subsequent Start-VMFailover is gated go/no-go on its result.
// The unplanned failover (a dead primary, ADR-0115 section 6.2) takes the same read with the opposite verdict: it goes ahead only when the
// read of the primary is never delivered (confirmPrimaryDown).

// These mirror the action names in server/internal/winmod/hyperv/replica (replica.go). jobs does not import that package.
const (
	actionReplicaReverse   = "hyperv.replica_reverse"
	actionReplicaStatus    = "hyperv.replica_status"
	actionReplicaUnplanned = "hyperv.replica_failover_unplanned"

	// codePrimaryUnconfirmed: the server could not take a fresh read of the primary to confirm it is prepared, so the
	// switch-over was not started (fail safe). Distinct from replica_state_unknown, which the preflight raises.
	codePrimaryUnconfirmed = "replica_primary_unconfirmed"
	// codePrimaryOnline: the primary received the server's read (it is not down), so the unplanned failover was not started. The same code
	// as hyperv.CodePrimaryOnline, which the preflight gives when the primary's agent was in touch recently.
	codePrimaryOnline = "primary_online"
)

// switchOverReadBudget and switchOverPollInterval bound the prelude's wait for the primary's read. They are variables so a
// test can shrink them.
var (
	switchOverReadBudget   = 20 * time.Second
	switchOverPollInterval = 500 * time.Millisecond
	// unplannedReadWait is how long the unplanned failover waits for its read of the primary NOT to be delivered: a primary whose agent is
	// connected takes a queued job within a second or two.
	unplannedReadWait = 20 * time.Second
)

// isReplicaSwitchOver says a request is a planned switch-over (the only operation that takes the F1 prelude).
func isReplicaSwitchOver(action string, params []byte) bool {
	if action != actionReplicaReverse {
		return false
	}
	var p struct {
		SwitchOver bool `json:"switchOver"`
	}
	return json.Unmarshal(params, &p) == nil && p.SwitchOver
}

// confirmPrimaryForSwitchOver is the F1 prelude. It first authorizes the caller to act on the primary (so the server never
// reads a host for an unauthorized request), then dispatches the server's own HOST-WIDE read of the primary (the request's
// peerDeviceId) and refuses the switch-over unless that read settles successfully within the budget. A host-wide read lands
// in the params_hash=” snapshot that the switch-over's preflight (readReplicaHost) reads, so no new parser is needed and
// the ages are computed on the clocks the verdict compares against. The read is a plain PermHyperVView read (not gated), so
// it writes no hyperv_operations row and cannot bump the "newest operation" recency check.
func (s *Service) confirmPrimaryForSwitchOver(ctx context.Context, c access.Caller, a winmod.Action, device uuid.UUID, params []byte) error {
	var p struct {
		PeerDeviceID string `json:"peerDeviceId"`
	}
	if err := json.Unmarshal(params, &p); err != nil {
		return err
	}
	peer, err := uuid.Parse(p.PeerDeviceID)
	if err != nil {
		return apperr.Invalid("params.peerDeviceId", "Name the primary host to confirm before the switch-over.")
	}
	// Authorize the caller to act on the primary at its site before any read is dispatched (ADR-0117 F1): the gate's own
	// peer-identity check, in a read-only transaction in the caller's scope, so an unauthorized request is refused (and leaves
	// no job) exactly as the two-host preflight would refuse it.
	if err := s.authorizePeer(ctx, c, a, device, params, nil); err != nil {
		return err
	}
	sys := access.System("hyperv_switchover")
	// A host-wide read (no vmId) so it lands in the snapshot the gate reads; Automatic marks it a server read in the audit.
	read, err := s.RunWinmod(ctx, sys, WinmodInput{DeviceID: peer, Action: actionReplicaStatus, Automatic: true})
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, switchOverReadBudget)
	defer cancel()
	for {
		res, err := s.ReadWinmodResult(ctx, sys, read.RunID)
		if err != nil {
			if ctx.Err() != nil {
				return unconfirmedPrimary("the primary did not confirm it is prepared within the time allowed")
			}
			return err
		}
		switch res.Status {
		case StatusSucceeded:
			if res.OK != nil && *res.OK {
				// The fresh snapshot now exists (written in the same transaction as the result); the switch-over's own
				// preflight will judge it via switchOrder.
				return nil
			}
			return unconfirmedPrimary("the read of the primary did not succeed")
		case StatusFailed, StatusTimedOut, StatusCanceled, StatusExpired, StatusLost:
			return unconfirmedPrimary("the primary did not report its replication (" + res.Status + ")")
		}
		// queued / sent / running: wait and poll again, within the budget.
		select {
		case <-ctx.Done():
			return unconfirmedPrimary("the primary did not confirm it is prepared within the time allowed")
		case <-time.After(switchOverPollInterval):
		}
	}
}

// authorizePeer runs the gate's peer authorization (AuthorizeSwitchOverPeer) in a read-only transaction in the caller's scope, before the
// server dispatches any read for the request.
func (s *Service) authorizePeer(ctx context.Context, c access.Caller, a winmod.Action, device uuid.UUID, params []byte, acks []string) error {
	var plain map[string]any
	if err := json.Unmarshal(params, &plain); err != nil {
		return err
	}
	return s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var org uuid.UUID
		switch err := tx.QueryRow(ctx, `SELECT organization_id FROM devices WHERE id = $1`, device).Scan(&org); {
		case errors.Is(err, pgx.ErrNoRows):
			return apperr.NotFound()
		case err != nil:
			return err
		}
		return s.operations.AuthorizeSwitchOverPeer(ctx, tx,
			winmod.OperationRequest{Caller: c, Device: winmod.OperationDevice{ID: device, Org: org}, Action: a, Params: plain, Acks: acks})
	})
}

// confirmPrimaryDown is gate 2 of the unplanned failover (ADR-0115 section 6.2): the server's own read of the primary must FAIL. After the
// gate's cheap checks (the peer's identity and the caller's permission at its site, the typed acknowledgement, and gate 1: no contact from
// the primary's agent for ten minutes), the server queues a host-wide replica_status read of the primary and watches it for
// unplannedReadWait. The failover goes on only if the read was never delivered; a read the primary took (sent, running, or any result,
// success or failure) means the primary is not down, and anything the server cannot tell refuses. The read stays queued: when the primary
// comes back it is read at once, which the split-brain watcher and the console use.
func (s *Service) confirmPrimaryDown(ctx context.Context, c access.Caller, a winmod.Action, device uuid.UUID, params []byte, acks []string) error {
	var p struct {
		PeerDeviceID string `json:"peerDeviceId"`
	}
	if err := json.Unmarshal(params, &p); err != nil {
		return err
	}
	peer, err := uuid.Parse(p.PeerDeviceID)
	if err != nil {
		return apperr.Invalid("params.peerDeviceId", "Name the primary host that is down.")
	}
	if err := s.authorizePeer(ctx, c, a, device, params, acks); err != nil {
		return err
	}
	sys := access.System("hyperv_unplanned_failover")
	read, err := s.RunWinmod(ctx, sys, WinmodInput{DeviceID: peer, Action: actionReplicaStatus, Automatic: true})
	if err != nil {
		return err
	}
	until := time.Now().Add(unplannedReadWait)
	for {
		delivered, err := s.runDelivered(ctx, read.RunID)
		if err != nil {
			return err
		}
		if delivered {
			return apperr.Conflict(codePrimaryOnline, "The primary answered the server's read just now, so it is not down. Nothing was started. Use a planned failover, which loses nothing.")
		}
		if !time.Now().Before(until) {
			return nil
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(switchOverPollInterval):
		}
	}
}

// runDelivered says a run reached its device: it was sent once (a send the channel took back counts as not sent), or it is in any state other
// than queued, expired or canceled.
func (s *Service) runDelivered(ctx context.Context, run uuid.UUID) (bool, error) {
	var delivered bool
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT sent_at IS NOT NULL OR started_at IS NOT NULL OR deliveries > 0 OR status NOT IN ('queued', 'expired', 'canceled')
			FROM job_runs WHERE id = $1`, run).Scan(&delivered)
	})
	return delivered, err
}

// unconfirmedPrimary is the fail-safe refusal: the server could not confirm the primary, so the switch-over is not started.
func unconfirmedPrimary(why string) error {
	return apperr.Conflict(codePrimaryUnconfirmed,
		"The switch-over was not started: the server could not confirm the primary is prepared for failover ("+why+
			"). Make sure the primary host is online, open its Replication section, and try again. A failover is never started on an unconfirmed primary.")
}
