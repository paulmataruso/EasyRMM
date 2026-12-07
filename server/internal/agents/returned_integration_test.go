//go:build integration

package agents

import (
	"context"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// A heartbeat after a long silence tells the device-change record that the agent is back; one right after another does not.
func TestHeartbeatAfterASilenceTellsThatTheAgentReturned(t *testing.T) {
	f := newFixture(t)
	d, _ := f.enroll(f.hq, "win")
	var back []uuid.UUID
	f.svc.SetOnReturn(func(_ context.Context, device uuid.UUID) { back = append(back, device) })
	req := agentproto.HeartbeatRequest{}
	if _, err := f.beatDefender(d, req); err != nil {
		t.Fatal(err)
	}
	if _, err := f.beatDefender(d, req); err != nil {
		t.Fatal(err)
	}
	n := len(back)
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(f.ctx, `UPDATE devices SET agent_last_seen_at = now() - interval '1 hour' WHERE id = $1`, d.ID)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := f.beatDefender(d, req); err != nil {
		t.Fatal(err)
	}
	if len(back) != n+1 || back[len(back)-1] != d.ID {
		t.Fatalf("returned calls %d, want %d", len(back), n+1)
	}
}
