//go:build integration

package agents

import (
	"net/netip"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// A heartbeat that relinks a node runs while the MeshCentral sync holds the
// holder's row and is about to update the heartbeat's device. It waits for the
// sync before it holds anything, so neither waits on the other (deadlock).
func TestRelinkDoesNotDeadlockWithTheDeviceSync(t *testing.T) {
	f := newFixture(t)
	holder, _ := f.enroll(f.hq, "dc-1")
	node := nodeHex()
	f.beat(holder, "dc-1", node)
	stored := f.nodeOf(holder.ID)
	d, _ := f.enroll(f.hq, "dc-1")

	beat := make(chan error, 1)
	err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		// What the sync does first.
		if err := database.LockMeshLinks(f.ctx, tx); err != nil {
			return err
		}
		if _, err := tx.Exec(f.ctx, `SELECT 1 FROM devices WHERE mesh_node_id = $1 FOR KEY SHARE`, stored); err != nil {
			return err
		}
		go func() {
			_, err := f.svc.Heartbeat(f.ctx, d, netip.MustParseAddr("192.0.2.10"), agentproto.HeartbeatRequest{Facts: agentproto.Facts{
				Hostname: "dc-1", Platform: "linux", Arch: "amd64", AgentVersion: "1", MeshNodeID: node,
			}})
			beat <- err
		}()
		time.Sleep(time.Second) // the heartbeat reaches whatever it waits for
		_, err := tx.Exec(f.ctx, `UPDATE devices SET remote_online = true WHERE id = $1`, d.ID)
		return err
	})
	if err != nil {
		t.Fatalf("the sync: %v", err)
	}
	if err := <-beat; err != nil {
		t.Fatalf("the heartbeat: %v", err)
	}
	if f.nodeOf(d.ID) != stored || f.nodeOf(holder.ID) != "" {
		t.Error("the node did not go to the newer record")
	}
}
