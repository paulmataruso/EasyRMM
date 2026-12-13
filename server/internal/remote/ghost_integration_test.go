//go:build integration

package remote

import (
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/meshcentral"
)

// TestRemovalDuringSyncLeavesNoGhostDevice runs the device sync while a
// device's removal is in flight: the removal has deleted the device and
// remembered its node but has not committed. The node must not become a
// discovered device once the removal commits.
func TestRemovalDuringSyncLeavesNoGhostDevice(t *testing.T) {
	r := newRig(t)
	acme := r.org("Acme")
	hq := r.site(acme.ID, "HQ")
	r.reconcile()
	meshID := r.meshOfSite(hq.ID)

	const node = "node//ghost-a"
	var id uuid.UUID
	err := r.db.InTx(r.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(r.ctx, `INSERT INTO devices (organization_id, site_id, name, hostname, os_description, platform,
				mesh_node_id, agent_public_key, enrolled_at, agent_last_seen_at)
			VALUES ($1, $2, 'HV-WIN-A', 'HV-WIN-A', 'Agent OS', 'windows', $3, $4, now(), now()) RETURNING id`,
			acme.ID, hq.ID, node, []byte(uuid.NewString()[:32])).Scan(&id)
	})
	if err != nil {
		t.Fatal(err)
	}
	f := &flakyMesh{Mesh: r.mesh, nodes: []meshcentral.Node{
		{ID: node, MeshID: meshID, Name: "HV-WIN-A", OSDesc: "Microsoft Windows Server 2025", Agent: meshcentral.AgentInfo{Type: 4}},
	}}
	svc := New(r.db, r.audit, f, r.svc.cfg, r.log)

	removing, commit, removed := make(chan struct{}), make(chan struct{}), make(chan error, 1)
	go func() {
		removed <- r.db.InTx(r.ctx, database.System, func(tx pgx.Tx) error {
			// What agents.retire does: lock, remember the node, delete.
			if _, err := tx.Exec(r.ctx, `SELECT 1 FROM devices WHERE id = $1 FOR UPDATE`, id); err != nil {
				return err
			}
			if _, err := tx.Exec(r.ctx, `INSERT INTO retired_devices (device_id, organization_id, site_id, name, mesh_node_id, expires_at, platform)
				VALUES ($1, $2, $3, 'HV-WIN-A', $4, now() + interval '90 days', 'windows')`, id, acme.ID, hq.ID, node); err != nil {
				return err
			}
			if _, err := tx.Exec(r.ctx, `DELETE FROM devices WHERE id = $1`, id); err != nil {
				return err
			}
			close(removing)
			<-commit
			return nil
		})
	}()
	<-removing

	synced := make(chan error, 1)
	go func() { synced <- svc.SyncDevices(r.ctx) }()
	time.Sleep(time.Second) // the sync reaches whatever it waits for
	close(commit)
	if err := <-removed; err != nil {
		t.Fatal(err)
	}
	if err := <-synced; err != nil {
		t.Fatal(err)
	}
	if n := r.count(`SELECT count(*) FROM devices WHERE mesh_node_id = $1`, node); n != 0 {
		t.Errorf("devices holding the removed device's node = %d, want 0", n)
	}
}
