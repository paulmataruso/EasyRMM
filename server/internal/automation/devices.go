package automation

import (
	"context"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// offlineSettle is how long after the engine starts that it waits before
// it announces devices as offline: they only look quiet because the server
// was not listening, and each would then be announced offline and back.
const offlineSettle = 5 * time.Minute

type deviceKey struct{ id, org uuid.UUID }

// AnnounceOffline emits a device_offline event for each device whose agent
// has gone quiet (its online time passed) and was not yet announced for
// that time, and returns how many. The claim is one UPDATE, so each device
// is announced once even when several servers look together. The device's
// next heartbeat announces it back (device_online, from the agents'
// service).
func (e *Engine) AnnounceOffline(ctx context.Context) (int, error) {
	var gone []deviceKey
	err := e.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `UPDATE devices SET offline_announced_until = agent_online_until
			WHERE agent_online_until < $1 AND offline_announced_until IS DISTINCT FROM agent_online_until
			  AND agent_public_key IS NOT NULL AND agent_uninstalled_at IS NULL AND NOT quick_assist
			RETURNING id, organization_id`, e.now())
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var k deviceKey
			if err := rows.Scan(&k.id, &k.org); err != nil {
				return err
			}
			gone = append(gone, k)
		}
		return rows.Err()
	})
	if err != nil {
		return 0, err
	}
	for _, k := range gone {
		e.Emit(DeviceEvent{Type: EventDeviceOffline, Device: k.id, Org: k.org})
	}
	return len(gone), nil
}
