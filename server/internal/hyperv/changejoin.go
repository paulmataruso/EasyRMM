package hyperv

import (
	"context"
	"errors"
	"fmt"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
)

// The join with device changes (package changes, docs/notes/feat-device-changes.md). The two subsystems each keep one
// record per computer that forbids the other's writes:
//
//   - a Hyper-V operation (hyperv_operations, settled_at IS NULL, as host or peer) forbids a firewall, SSH or other
//     device change: ChangeBlocker is registered with changes.AddBlocker;
//   - an armed change (device_changes, armed or reverting) forbids a Hyper-V operation, and the delete of files:
//     the changes service refuses it at job creation (the actions are registered with RegisterWrites), and
//     checkStart asks again, under the host lock, through the ChangeGate.
//
// Both sides take the same lock, the per-host advisory lock of lockHost, before they read the other's record, so two
// requests at once cannot both pass. Keep and revert-now jobs of a change are never held by an operation's hold
// (jobs.NativeJob.ChangeControl).

// ChangeGate is changes.Service.Gate: it refuses (revert_pending) a write while the computer has an open change.
type ChangeGate func(ctx context.Context, tx pgx.Tx, device uuid.UUID, kind, action string) error

// SetChangeGate gives the service the device-change gate, which checkStart asks under the host lock.
func (s *Service) SetChangeGate(g ChangeGate) { s.changeGate = g }

// ChangeBlocker is a changes.Blocker: it says why an open Hyper-V operation on the computer, as host or as a peer,
// forbids a change. It takes the host lock first, so it reads the records after any operation that was starting.
func (s *Service) ChangeBlocker(ctx context.Context, tx pgx.Tx, device uuid.UUID) (string, error) {
	if err := lockHost(ctx, tx, device); err != nil {
		return "", err
	}
	var name, action string
	err := tx.QueryRow(ctx, `SELECT d.name, o.action FROM hyperv_operations o JOIN devices d ON d.id = o.device_id
		WHERE o.settled_at IS NULL AND (o.device_id = $1 OR $1 = ANY (o.peer_device_ids))
		ORDER BY o.created_at LIMIT 1`, device).Scan(&name, &action)
	switch {
	case err == nil:
		return fmt.Sprintf("A Hyper-V operation (%s on %s) is still open on this computer. Let it finish, or close it, first.", action, name), nil
	case errors.Is(err, pgx.ErrNoRows):
		return "", nil
	}
	return "", err
}

// checkChange asks the change gate, under the host lock, whether the action may start.
func (s *Service) checkChange(ctx context.Context, tx pgx.Tx, device uuid.UUID, action string) error {
	if s.changeGate == nil {
		return nil
	}
	return s.changeGate(ctx, tx, device, "winmod", action)
}
