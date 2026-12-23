//go:build integration

package remote

import (
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// The device sync waits for a heartbeat that is relinking a node, so the two
// never wait on each other's device rows.
func TestDeviceSyncWaitsForARelink(t *testing.T) {
	r := newRig(t)
	r.reconcile()

	synced := make(chan error, 1)
	err := r.db.InTx(r.ctx, database.System, func(tx pgx.Tx) error {
		if err := database.LockMeshLinks(r.ctx, tx); err != nil {
			return err
		}
		go func() { synced <- r.svc.SyncDevices(r.ctx) }()
		select {
		case err := <-synced:
			t.Errorf("the sync did not wait: %v", err)
			synced <- err
		case <-time.After(time.Second):
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := <-synced; err != nil {
		t.Fatal(err)
	}
}
