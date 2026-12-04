package engine

import (
	"context"
	"encoding/json"
	"slices"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/compliance"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/scan"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// The winmod executor in the scan (ADR-0078, section 4). A control that names a Windows module's read action is judged
// from the result that module stored (scan.EvalWinmod), for the computer chosen to do the domain's work (ADR-0075,
// section 3): the scan asks the Active Directory module which one that is. The scan starts no module job of its own;
// the module's own schedule keeps its result fresh, and the result is stamped with the time the module read it, so a
// result that is old shows as old, and past the organization's window as stale.

// winmodMarker is the module list of the scan job that stands for a computer's winmod controls.
const winmodMarker = "@winmod"

// Controllers names, for an organization, the computer chosen for each domain. It is implemented by the Active
// Directory module (activedirectory.Service) in the server's wiring.
type Controllers interface {
	// Chosen lists the chosen controller of each domain of the organization, one computer each.
	Chosen(ctx context.Context, org uuid.UUID) ([]uuid.UUID, error)
}

// SetControllers gives the scan the source of the chosen controllers. Without one, winmod controls are not read.
func (s *Service) SetControllers(c Controllers) {
	s.mu.Lock()
	s.controllers = c
	s.mu.Unlock()
}

func (s *Service) chosenControllers(ctx context.Context, org uuid.UUID) ([]uuid.UUID, error) {
	s.mu.Lock()
	c := s.controllers
	s.mu.Unlock()
	if c == nil {
		return nil, nil
	}
	return c.Chosen(ctx, org)
}

// winmodControlsOf loads a profile's winmod controls at their latest versions.
func winmodControlsOf(ctx context.Context, tx pgx.Tx, profile string) ([]scan.WinmodControl, error) {
	rows, err := tx.Query(ctx, `SELECT c.id, c.version, c.executor_ref FROM compliance_profile_controls pc
		JOIN compliance_profiles p ON p.key = pc.profile_key AND p.version = pc.profile_version
		JOIN LATERAL (SELECT * FROM compliance_controls x WHERE x.id = pc.control_id ORDER BY x.version DESC LIMIT 1) c ON true
		WHERE pc.profile_key = $1 AND c.executor = $2 ORDER BY c.id`, profile, compliance.ExecWinmod)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []scan.WinmodControl
	for rows.Next() {
		var c scan.WinmodControl
		if err := rows.Scan(&c.ID, &c.Version, &c.Ref); err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

// winmodDevices are the chosen controllers that are among the scan's computers.
func winmodDevices(chosen []uuid.UUID, devs []device) []uuid.UUID {
	var out []uuid.UUID
	for _, id := range chosen {
		if slices.ContainsFunc(devs, func(d device) bool { return d.id == id && d.platform == compliance.PlatformWindows }) && !slices.Contains(out, id) {
			out = append(out, id)
		}
	}
	return out
}

// ingestWinmod reads the stored results of the actions the controls name on one computer and writes a result for each
// control. A control whose action has no stored result is unknown, with the scan's own time.
func (s *Service) ingestWinmod(ctx context.Context, scanID, org, dev uuid.UUID, ctrls []scan.WinmodControl, sjID uuid.UUID) error {
	type snap struct {
		data  []byte
		taken time.Time
	}
	snaps := map[string]snap{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT action, data, taken_at FROM windows_module_snapshots
			WHERE device_id = $1 AND params_hash = '' AND action = ANY ($2)`, dev, scan.WinmodActions(ctrls))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var a string
			var sn snap
			if err := rows.Scan(&a, &sn.data, &sn.taken); err != nil {
				return err
			}
			snaps[a] = sn
		}
		return rows.Err()
	})
	if err != nil {
		return err
	}
	now := s.now()
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		batch := &pgx.Batch{}
		for _, c := range ctrls {
			sn, ok := snaps[c.Ref.Module+"."+c.Ref.Action]
			at := now
			var r scan.WinmodResult
			if ok {
				at = sn.taken
				r = scan.EvalWinmod(c, sn.data)
			} else {
				r = scan.EvalWinmod(c, nil)
				r.Observed = json.RawMessage(`{"reason":"the module has not read this yet"}`)
			}
			batch.Queue(`INSERT INTO compliance_results_history (organization_id, scan_id, device_id, control_id, control_version, state,
					observed, expected, checked_at)
				VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9) ON CONFLICT (scan_id, device_id, control_id) DO NOTHING`,
				org, scanID, dev, r.ControlID, r.ControlVersion, r.State, jsonOrNil(r.Observed), jsonOrNil(r.Expected), at)
		}
		if err := sendBatch(ctx, tx, batch); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `UPDATE compliance_scan_jobs SET ingested = true WHERE id = $1`, sjID)
		return err
	})
}
