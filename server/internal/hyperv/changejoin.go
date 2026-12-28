package hyperv

import (
	"context"
	"errors"
	"fmt"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The join with device changes (package changes, ADR-0101 and ADR-0099 section 1b). The two subsystems each keep one
// record per computer that forbids the other's writes:
//
//   - a Hyper-V operation (hyperv_operations, settled_at IS NULL, as host or peer) forbids a firewall, SSH or other
//     device change: ChangeBlocker is registered with changes.AddBlocker;
//   - an armed change (device_changes, armed or reverting) forbids a Hyper-V operation, and the delete of files:
//     the changes service refuses it at job creation (the actions are registered with RegisterWrites), and
//     checkStart asks again, under the host lock, through the ChangeGate.
//
// Both sides take the same lock, the per-host advisory lock of lockHost, before they read the other's record, so two
// requests at once cannot both pass. A pair's send does not count its own receive, which is open on the other host
// with this one as its peer: the gate runs for the send with that record named (winmod.WithOwnReceive), on both hosts,
// as Hyper-V's own rules leave it out (pairExempt). Keep and revert-now jobs of a change are never held by an operation's hold
// (jobs.NativeJob.ChangeControl).

// CodeOperationOpen refuses a device change, or a Hyper-V operation, while another Hyper-V operation is open on the
// computer. It is not revert_pending, which is a device change that is not yet kept.
const CodeOperationOpen = "hyperv_operation_open"

// ChangeGate is changes.Service.Gate: it refuses a write while the computer has an open change (revert_pending) or an
// open Hyper-V operation (hyperv_operation_open).
type ChangeGate func(ctx context.Context, tx pgx.Tx, device uuid.UUID, kind, action string) error

// SetChangeGate gives the service the device-change gate, which checkStart asks under the host lock.
func (s *Service) SetChangeGate(g ChangeGate) { s.changeGate = g }

// ChangeBlocker is a changes.Blocker: it refuses (hyperv_operation_open) a change while a Hyper-V operation is open on
// the computer, as host or as a peer. It takes the host lock first, so it reads the records after any operation that was starting. The
// receive a send's gate names (winmod.OwnReceiveOf) is not counted.
func (s *Service) ChangeBlocker(ctx context.Context, tx pgx.Tx, device uuid.UUID) error {
	if err := lockHost(ctx, tx, device); err != nil {
		return err
	}
	var name, action string
	err := tx.QueryRow(ctx, `SELECT d.name, o.action FROM hyperv_operations o JOIN devices d ON d.id = o.device_id
		WHERE o.settled_at IS NULL AND (o.device_id = $1 OR $1 = ANY (o.peer_device_ids)) AND o.id <> $2
		ORDER BY o.created_at LIMIT 1`, device, winmod.OwnReceiveOf(ctx)).Scan(&name, &action)
	switch {
	case err == nil:
		return apperr.Conflict(CodeOperationOpen, fmt.Sprintf("A Hyper-V operation (%s on %s) is still open on this computer. Let it finish, or close it, first.", action, name))
	case errors.Is(err, pgx.ErrNoRows):
		return nil
	}
	return err
}

// checkChange asks the change gate, under the host lock, whether the request's action may start on device (its host,
// or a pair's or replica's other host). A send's own receive is named, so the gate does not count it.
func (s *Service) checkChange(ctx context.Context, tx pgx.Tx, device uuid.UUID, req winmod.OperationRequest) error {
	if s.changeGate == nil {
		return nil
	}
	return s.changeGate(winmod.WithOwnReceive(ctx, pairExempt(req)), tx, device, "winmod", req.Action.Name)
}
