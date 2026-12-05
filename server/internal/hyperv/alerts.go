package hyperv

import (
	"context"
	"encoding/json"
	"slices"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// The alerts of an operation hang off the computer, have no policy (the server raises them), and carry the operation's
// ID as their subject, so there is one open alert per operation and kind.
const alertConflict = `ON CONFLICT (device_id, kind, subject) WHERE kind IN ('hyperv_operation_interrupted', 'hyperv_hold_expiring', 'hyperv_hold_long', 'hyperv_held_run') AND status <> 'resolved'`

// raiseInterrupted opens hyperv_operation_interrupted for a record that was interrupted, is unknown, or was found on the
// host: critical when the VM runs nowhere, a warning otherwise. It carries the safe-state sentence.
func (s *Service) raiseInterrupted(ctx context.Context, tx pgx.Tx, r *Record, text string) error {
	severity := "warning"
	if s.runsNowhere(ctx, tx, r) {
		severity = "critical"
	}
	label := r.Kind
	if r.VMName != nil && *r.VMName != "" {
		label = *r.VMName
	}
	detail := "The operation " + r.Action + " on " + label + " did not finish and is " + strings.ReplaceAll(r.State, "_", " ") + ". " + text +
		" Resume it, roll it back, or close it in the Tasks section."
	_, err := tx.Exec(ctx, `INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at)
		VALUES (NULL, $1, 'Hyper-V operation interrupted', $2, NULL, 0, $3, $4, $5, left($6, 500), 0, 0, now())
		`+alertConflict+` DO UPDATE SET detail = excluded.detail, severity = excluded.severity`,
		r.DeviceID, AlertInterrupted, severity, r.ID.String(), truncate(label, 200), detail)
	return err
}

// runsNowhere says the operation's VM is running on none of the hosts of the record, from their latest inventories. A
// record with no VM, or a VM no inventory lists, is not "nowhere": the warning is the safe default for what the server
// cannot see. A VM that an inventory lists as not running on every host is.
func (s *Service) runsNowhere(ctx context.Context, tx pgx.Tx, r *Record) bool {
	if r.VMID == nil || *r.VMID == "" {
		return false
	}
	hosts := append([]string{r.DeviceID.String()}, uuidStrings(r.PeerDeviceIDs)...)
	rows, err := tx.Query(ctx, `SELECT data FROM windows_module_snapshots WHERE device_id::text = ANY ($1) AND action = 'hyperv.inventory' AND params_hash = ''`, hosts)
	if err != nil {
		return false
	}
	defer rows.Close()
	listed := false
	for rows.Next() {
		var data []byte
		if rows.Scan(&data) != nil {
			return false
		}
		var inv struct {
			VMs []struct {
				ID    string `json:"id"`
				State string `json:"state"`
			} `json:"vms"`
		}
		if json.Unmarshal(data, &inv) != nil {
			continue
		}
		for _, v := range inv.VMs {
			if strings.EqualFold(strings.Trim(v.ID, "{}"), *r.VMID) {
				listed = true
				if strings.EqualFold(v.State, "running") {
					return false
				}
			}
		}
	}
	return listed
}

func uuidStrings[T interface{ String() string }](in []T) []string {
	out := make([]string, 0, len(in))
	for _, u := range in {
		out = append(out, u.String())
	}
	return out
}

// resolveAlerts closes the record's open alerts of the kinds.
func (s *Service) resolveAlerts(ctx context.Context, tx pgx.Tx, r *Record, kinds ...string) error {
	hosts := append([]string{r.DeviceID.String()}, uuidStrings(r.PeerDeviceIDs)...)
	_, err := tx.Exec(ctx, `UPDATE alerts SET status = 'resolved', resolved_at = now(), resolution = 'cleared'
		WHERE device_id::text = ANY ($1) AND kind = ANY ($2) AND subject = $3 AND status <> 'resolved'`, hosts, kinds, r.ID.String())
	return err
}

// raise opens a warning of a kind for a record.
func (s *Service) raise(ctx context.Context, tx pgx.Tx, r *Record, kind, name, text string) error {
	label := r.Kind
	if r.VMName != nil && *r.VMName != "" {
		label = *r.VMName
	}
	_, err := tx.Exec(ctx, `INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at)
		VALUES (NULL, $1, $2, $3, NULL, 0, 'warning', $4, $5, left($6, 500), 0, 0, now())
		`+alertConflict+` DO UPDATE SET detail = excluded.detail`,
		r.DeviceID, name, kind, r.ID.String(), truncate(label, 200), text)
	return err
}

// InventoryAction is the read of every VM, whose snapshot says where a VM runs.
const InventoryAction = "hyperv.inventory"

// reassessAlerts judges again the severity of the open hyperv_operation_interrupted alerts. A change drops the module's
// snapshots of its computer (the framework's rule), so the inventory that says where a VM runs is often missing when an
// operation is first found interrupted: the alert opens as a warning, and this pass makes it critical as soon as an
// inventory says the VM runs nowhere (and asks for the inventory when there is none).
func (s *Service) reassessAlerts(ctx context.Context) error {
	var asked []uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		asked = nil
		rows, err := tx.Query(ctx, `SELECT `+recordColumns+recordFrom+` JOIN alerts a ON a.subject = o.id::text AND a.kind = $1 AND a.status <> 'resolved'
			WHERE o.settled_at IS NULL AND o.vm_id IS NOT NULL ORDER BY o.created_at FOR UPDATE OF o`, AlertInterrupted)
		if err != nil {
			return err
		}
		var recs []*Record
		for rows.Next() {
			r, err := scanRecord(rows)
			if err != nil {
				rows.Close()
				return err
			}
			recs = append(recs, r)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		for _, r := range recs {
			severity := "warning"
			if s.runsNowhere(ctx, tx, r) {
				severity = "critical"
			}
			if _, err := tx.Exec(ctx, `UPDATE alerts SET severity = $3 WHERE kind = $1 AND subject = $2 AND status <> 'resolved' AND severity <> $3`,
				AlertInterrupted, r.ID.String(), severity); err != nil {
				return err
			}
			var have bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM windows_module_snapshots WHERE device_id = $1 AND action = $2 AND params_hash = '')`,
				r.DeviceID, InventoryAction).Scan(&have); err != nil {
				return err
			}
			if !have && !slices.Contains(asked, r.DeviceID) {
				asked = append(asked, r.DeviceID)
			}
		}
		return nil
	})
	if err != nil || s.start == nil {
		return err
	}
	for _, d := range asked {
		if err := s.start(ctx, system(), d, InventoryAction, nil); err != nil {
			s.log.Debug("hyperv: the inventory was not asked for", "device", d, "error", err)
		}
	}
	return nil
}
