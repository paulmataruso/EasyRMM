//go:build integration

package agents

import (
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// rc.39 proof 5b: the stale HV-WIN-A device, linked to a virtual machine of its Hyper-V host, could not be force-removed
// (DELETE /devices/{id} gave 500). A guest that is removed leaves its VM unlinked and the install records that named it keep their
// history.
func TestForceRemoveOfALinkedHyperVGuest(t *testing.T) {
	f := newUpdates(t, "new build", "v2")
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.org, SiteID: f.hq})
	host, _ := f.enroll(f.hq, "hv-host")
	guest, _ := f.enroll(f.hq, "hv-win-a")
	const vm = "8cbfa836-9d48-45a7-a280-dac6cfffcba2"
	f.exec(`INSERT INTO hyperv_guests (host_device_id, vm_id, organization_id, site_id, vm_name, state, guest_device_id, link_state, link_basis, candidates)
		VALUES ($1, $2, $3, $4, 'hv-win-a', 'running', $5, 'linked', 'install_token_unconfirmed', ARRAY[$5]::uuid[])`, host.ID, vm, f.org, f.hq, guest.ID)
	f.exec(`INSERT INTO hyperv_agent_installs (id, organization_id, site_id, host_device_id, vm_id, vm_name, os, state, operator_id, device_id, link_evidence, ended_at)
		VALUES (gen_random_uuid(), $1, $2, $3, $4, 'hv-win-a', 'windows', 'done', gen_random_uuid(), $5, 'install_token_unconfirmed', now())`, f.org, f.hq, host.ID, vm, guest.ID)
	f.exec(`INSERT INTO easypatch_devices (device_id, endpoint_id, state, linked_at) VALUES ($1, gen_random_uuid(), 'linked', now())`, guest.ID)
	if _, err := f.svc.RequestRemoval(f.ctx, admin, guest.ID); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.CancelRemoval(f.ctx, admin, guest.ID); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.ForceRemove(f.ctx, admin, guest.ID); err != nil {
		t.Fatalf("force remove: %v", err)
	}
	var state string
	var gid *string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT link_state, guest_device_id::text FROM hyperv_guests WHERE host_device_id = $1`, host.ID).Scan(&state, &gid)
	}); err != nil {
		t.Fatal(err)
	}
	if gid != nil || state == "linked" {
		t.Errorf("the VM is still %q with guest %v", state, gid)
	}
}
