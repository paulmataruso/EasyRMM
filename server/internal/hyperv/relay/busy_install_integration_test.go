//go:build integration

package relay

import (
	"context"
	"crypto/rand"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// A VM with an open agent install is busy for a console or a remote desktop session, in every open state and not after the install ended
// (ADR-0104, plan section 9: both directions).
func TestVMBusyWhileAnInstallIsOpen(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	id := func(sql string, args ...any) (out uuid.UUID) {
		t.Helper()
		if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(ctx, sql, args...).Scan(&out) }); err != nil {
			t.Fatal(err)
		}
		return
	}
	org := id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	site := id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org)
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	host := id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at) VALUES ($1, $2, 'HV', 'HV', 'windows', $3, now()) RETURNING id`, org, site, key)
	user := id(`INSERT INTO users (email, display_name) VALUES ('a@example.com', 'a') RETURNING id`)
	vm := uuid.NewString()
	exec := func(sql string, args ...any) {
		t.Helper()
		if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(ctx, sql, args...); return err }); err != nil {
			t.Fatal(err)
		}
	}
	busy := func() bool {
		t.Helper()
		var b bool
		if err := inst.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) (err error) { b, err = vmBusy(ctx, tx, host, vm); return }); err != nil {
			t.Fatal(err)
		}
		return b
	}
	if busy() {
		t.Fatal("a VM with nothing open is busy")
	}
	install := id(`INSERT INTO hyperv_agent_installs (id, organization_id, site_id, host_device_id, vm_id, vm_name, os, state, operator_id)
		VALUES (gen_random_uuid(), $1, $2, $3, $4, 'web', 'windows', 'pending', $5) RETURNING id`, org, site, host, vm, user)
	for _, state := range []string{"pending", "preflight", "starting", "installing", "enrolled", "enrolled_waiting_approval"} {
		exec(`UPDATE hyperv_agent_installs SET state = $2 WHERE id = $1`, install, state)
		if !busy() {
			t.Errorf("a VM with an install %s is not busy", state)
		}
	}
	for _, state := range []string{"enrolled_unverified", "done", "failed", "canceled"} {
		exec(`UPDATE hyperv_agent_installs SET state = $2, ended_at = CASE WHEN $2 IN ('done', 'failed', 'canceled') THEN now() END WHERE id = $1`, install, state)
		if busy() {
			t.Errorf("a VM with an install %s is busy", state)
		}
	}
}
