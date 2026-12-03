package easypatch

import (
	"context"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
)

// The alert for a device that stays without its EasyPatch agent (ADR-0096).
// It belongs to no policy; this pass opens and resolves it through the same
// alerts table as every other alert, so notification rules match it by the
// condition KindPatchingAgentMissing like any other.

// KindPatchingAgentMissing is the alert's kind.
const KindPatchingAgentMissing = monitoring.KindPatchingAgentMissing

// GapGrace is how long a device may lack a linked EasyPatch agent before the
// alert opens: long enough for the install sweep, its three tries an hour
// apart and the hour's wait after a success that left nothing.
const GapGrace = 4 * time.Hour

// gapSQL lists the devices of patched organizations ($1) that should have a
// linked EasyPatch agent and do not, with why.
const gapSQL = `SELECT d.id AS device_id, pa.reason
	FROM devices d ` + devices.PatchingAgentJoin + `
	WHERE d.organization_id = ANY ($1) AND pa.state IN ('missing', 'installing', 'install_failed', 'not_linked')
	  AND NOT ` + devices.LeavingSQL

// GapAlerts judges the alert at the service's clock: it notes since when each
// device has lacked its agent, opens the alert for the ones past GapGrace, and
// resolves it once the device has the agent, is not meant to have one, or is
// outside what the server may act on. Like other automatic behaviour it
// leaves organizations outside the development scope alone.
func (s *Service) GapAlerts(ctx context.Context) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		now := s.now().UTC()
		rows, err := tx.Query(ctx, `SELECT organization_id FROM easypatch_organizations`)
		if err != nil {
			return err
		}
		orgs := []uuid.UUID{}
		for rows.Next() {
			var o uuid.UUID
			if err := rows.Scan(&o); err != nil {
				rows.Close()
				return err
			}
			if devscope.Allowed(o) {
				orgs = append(orgs, o)
			}
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}

		// The timer follows the condition: a row goes when the gap does.
		if _, err := tx.Exec(ctx, `DELETE FROM patching_agent_gaps g WHERE NOT EXISTS (SELECT 1 FROM (`+gapSQL+`) x WHERE x.device_id = g.device_id)`, orgs); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO patching_agent_gaps (device_id, since) SELECT x.device_id, $2 FROM (`+gapSQL+`) x
			ON CONFLICT (device_id) DO NOTHING`, orgs, now); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE alerts a SET status = 'resolved', resolved_at = $1, resolution = 'cleared'
			WHERE a.kind = $2 AND a.status <> 'resolved'
			  AND NOT EXISTS (SELECT 1 FROM patching_agent_gaps g WHERE g.device_id = a.device_id AND g.since <= $1::timestamptz - make_interval(secs => $3))`,
			now, KindPatchingAgentMissing, GapGrace.Seconds()); err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at)
			SELECT NULL, g.device_id, 'EasyPatch agent missing', $3, NULL, 0, 'warning', 'easypatch-agent', 'EasyPatch agent',
				left(x.reason, 500), extract(epoch FROM $2::timestamptz - g.since) / 3600, extract(epoch FROM $2::timestamptz - g.since) / 3600, $2
			FROM patching_agent_gaps g JOIN (`+gapSQL+`) x ON x.device_id = g.device_id
			WHERE g.since <= $2::timestamptz - make_interval(secs => $4)
			ON CONFLICT (device_id, subject) WHERE kind = 'patching_agent_missing' AND status <> 'resolved'
			DO UPDATE SET detail = excluded.detail, last_value = excluded.last_value`, orgs, now, KindPatchingAgentMissing, GapGrace.Seconds())
		return err
	})
}
