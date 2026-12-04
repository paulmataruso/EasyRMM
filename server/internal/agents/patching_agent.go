package agents

import (
	"context"

	"github.com/jackc/pgx/v5"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// queuePatchingAgent makes a new device install the EasyPatch agent too
// (ADR-0096, amended: "installing one agent installs both"). It queues the
// install the way the organization's automatic installs do, but whether or
// not the organization has them on: the install waits for the device's first
// inventory and its next heartbeat (see easypatch.agentHeartbeat). The same
// code serves every platform and both ways in, a token and an approval.
//
// Nothing is queued where the device cannot take the agent (another
// platform or processor, a Quick Assist computer) or the organization has no
// patching organization; the console's check says so there. Failing here never
// fails an enrollment.
func queuePatchingAgent(ctx context.Context, tx pgx.Tx, deviceID uuid.UUID) error {
	_, err := tx.Exec(ctx, `INSERT INTO easypatch_installs (device_id, state, automatic)
		SELECT d.id, 'waiting', true FROM devices d
		JOIN easypatch_organizations l ON l.organization_id = d.organization_id
		WHERE d.id = $1 AND NOT d.quick_assist AND d.platform IN ('windows', 'linux') AND d.agent_arch IN ('amd64', 'arm64')
		ON CONFLICT (device_id) DO NOTHING`, deviceID)
	return err
}

// queuePatchingAgents does it for devices an approval just made, which that
// transaction's scope may not write to; a failure is logged.
func (s *Service) queuePatchingAgents(ctx context.Context, ids []uuid.UUID) {
	if len(ids) == 0 {
		return
	}
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		for _, id := range ids {
			if err := queuePatchingAgent(ctx, tx, id); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		s.log.Warn("agents: queueing the EasyPatch agent for approved devices failed", "error", err)
	}
}
