// Package blockers says what keeps a computer where it is: the open Hyper-V operations. It is a package of its own so that the
// device move and the device removal can ask without importing the Hyper-V module (which imports them).
package blockers

import (
	"context"
	"fmt"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// Blocker is something that keeps a computer where it is: an open Hyper-V operation.
type Blocker struct {
	OperationID uuid.UUID
	Kind        string
	Action      string
	VMName      string
	State       string
}

// BlockersOf lists what stops a retire or an organization move of the device: the open operations where it is the host
// or a peer. It never reads the database outside the caller's transaction. Wave 3 adds relationships here, and the two
// callers (the move and the removal) do not change.
func BlockersOf(ctx context.Context, tx pgx.Tx, device uuid.UUID) ([]Blocker, error) {
	rows, err := tx.Query(ctx, `SELECT id, kind, action, coalesce(vm_name, ''), state FROM hyperv_operations
		WHERE settled_at IS NULL AND (device_id = $1 OR $1 = ANY (peer_device_ids)) ORDER BY created_at`, device)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Blocker
	for rows.Next() {
		var b Blocker
		if err := rows.Scan(&b.OperationID, &b.Kind, &b.Action, &b.VMName, &b.State); err != nil {
			return nil, err
		}
		out = append(out, b)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	rows.Close()
	// An agent install that is still open in one of the host's virtual machines keeps the host where it is, too: its token and its link name
	// this host and its organization (ADR-0104).
	installs, err := tx.Query(ctx, `SELECT id, vm_name, state FROM hyperv_agent_installs
		WHERE host_device_id = $1 AND state IN ('pending', 'preflight', 'starting', 'installing', 'enrolled', 'enrolled_waiting_approval') ORDER BY created_at`, device)
	if err != nil {
		return nil, err
	}
	defer installs.Close()
	for installs.Next() {
		b := Blocker{Kind: "agent_install", Action: "vm_agent_install_start"}
		if err := installs.Scan(&b.OperationID, &b.VMName, &b.State); err != nil {
			return nil, err
		}
		out = append(out, b)
	}
	return out, installs.Err()
}

// BlockedError is the refusal for a computer with open operations: 409 hyperv_operation_open. name is the computer's name.
func BlockedError(name string, blockers []Blocker) error {
	if len(blockers) == 0 {
		return nil
	}
	var what []string
	for _, b := range blockers {
		w := strings.ReplaceAll(b.Kind, "_", " ")
		if b.VMName != "" {
			w += " of " + b.VMName
		}
		what = append(what, w+" ("+strings.ReplaceAll(b.State, "_", " ")+")")
	}
	return apperr.ConflictCounts("hyperv_operation_open",
		fmt.Sprintf("%s has Hyper-V operations that are not finished: %s. Finish, roll back or close them in the Hyper-V Tasks section first.", name, strings.Join(what, ", ")),
		map[string]int{"operations": len(blockers)})
}

// CheckBlockers is BlockersOf and BlockedError in one call, for the retire and the move.
func CheckBlockers(ctx context.Context, tx pgx.Tx, device uuid.UUID, name string) error {
	b, err := BlockersOf(ctx, tx, device)
	if err != nil {
		return err
	}
	return BlockedError(name, b)
}
