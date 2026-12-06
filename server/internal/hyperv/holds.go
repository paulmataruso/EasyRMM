package hyperv

import (
	"context"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// The server's reboot hold (plan section 1b.4, contract section 3.4). A record holds its computer in every open state.
// The hold lapses when nothing has moved for the organization's hypervRebootHoldHours, or at the hard ceiling of seven
// days from its start, whichever comes first; one that is interrupted, unknown or adopted can only lapse at the ceiling,
// because it can never make progress by itself (decided in review: contract note 3). A person ends one with hold_release
// or op_close.
//
// Only the server's clock is used: "last progress" is the server's time when it saw the journal change.

// EvaluateHolds lapses the holds that ran out and raises the warnings: hyperv_hold_expiring an hour before a stalled hold
// lapses, and hyperv_hold_long when an operation that is still progressing has run longer than the limit. It returns how
// many holds it lapsed.
func (s *Service) EvaluateHolds(ctx context.Context) (lapsed int, err error) {
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		lapsed = 0
		rows, err := tx.Query(ctx, `SELECT `+recordColumns+recordFrom+` WHERE o.settled_at IS NULL AND o.hold ORDER BY o.created_at FOR UPDATE OF o`)
		if err != nil {
			return err
		}
		var open []*Record
		for rows.Next() {
			r, err := scanRecord(rows)
			if err != nil {
				rows.Close()
				return err
			}
			open = append(open, r)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		now := s.now()
		for _, r := range open {
			ceiling := time.Duration(r.CeilingSeconds) * time.Second
			stalled := time.Duration(r.StalledSeconds) * time.Second
			if r.State == StateInterrupted || r.State == StateUnknown || r.State == StateAdopted {
				stalled = ceiling
			}
			total, idle := now.Sub(r.HoldStartedAt), now.Sub(r.LastProgressAt)
			var why string
			switch {
			case total >= ceiling:
				why = "the seven-day ceiling"
			case idle >= stalled:
				why = fmt.Sprintf("no progress for %d hours", int(stalled.Hours()))
			}
			if why != "" {
				if _, err := tx.Exec(ctx, `UPDATE hyperv_operations SET hold = false WHERE id = $1`, r.ID); err != nil {
					return err
				}
				lapsed++
				if err := s.resolveAlerts(ctx, tx, r, AlertExpiring); err != nil {
					return err
				}
				if err := s.auditOp(ctx, tx, audit.SystemActor("hyperv"), "hyperv.hold_lapsed", r, map[string]any{"why": why, "state": r.State}); err != nil {
					return err
				}
				continue
			}
			label := r.Kind
			if r.VMName != nil && *r.VMName != "" {
				label = *r.VMName
			}
			if stalled-idle <= ExpiringWarning && stalled < ceiling && r.HoldExpiringAt == nil {
				if err := s.raise(ctx, tx, r, AlertExpiring, "Hyper-V hold ending",
					fmt.Sprintf("The operation on %s has made no progress for a long time. In about an hour its hold on restarts and shutdowns ends, and held restarts can go ahead.", label)); err != nil {
					return err
				}
				if _, err := tx.Exec(ctx, `UPDATE hyperv_operations SET hold_expiring_at = now() WHERE id = $1`, r.ID); err != nil {
					return err
				}
			}
			if idle < stalled && total >= stalled && r.HoldLongAt == nil {
				if err := s.raise(ctx, tx, r, AlertLong, "Hyper-V operation taking long",
					fmt.Sprintf("The operation on %s has run longer than %d hours and is still making progress. It keeps holding restarts and shutdowns.", label, int(stalled.Hours()))); err != nil {
					return err
				}
				if _, err := tx.Exec(ctx, `UPDATE hyperv_operations SET hold_long_at = now() WHERE id = $1`, r.ID); err != nil {
					return err
				}
			}
		}
		return nil
	})
	return lapsed, err
}
