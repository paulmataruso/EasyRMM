//go:build integration

package jobs

import (
	"context"
	"encoding/json"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// An action that ends a virtual machine's run is refused, before a job exists, while the VM guard says an agent install is open in it
// (ADR-0104): turning off, resetting, shutting down, restarting, saving and deleting. A start, a pause and a resume end nothing, and
// the same action on another VM is not refused.
func TestWinmodVMGuardRefusesWhatEndsTheVM(t *testing.T) {
	f := lifecycleFixture(t)
	siteAdmin := f.user("sa-guard@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-GUARD", "windows")
	var asked []string
	f.svc.SetVMGuard(func(_ context.Context, _ pgx.Tx, host uuid.UUID, vmID, action string) error {
		asked = append(asked, action+" "+vmID)
		if host == dev && vmID == lcVM {
			return apperr.Conflict("agent_install_running", "An agent install is running in this virtual machine.")
		}
		return nil
	})
	run := func(action, vm string) error {
		p, _ := json.Marshal(map[string]string{"vmId": vm, "vmName": "hv-guest-1"})
		_, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv." + action, Params: p, Confirm: "hyperv." + action + ":hv-guest-1"})
		return err
	}
	before := f.count(`SELECT count(*) FROM jobs`)
	for _, a := range []string{"vm_turn_off", "vm_reset", "vm_shutdown", "vm_restart", "vm_save", "vm_delete"} {
		err := run(a, lcVM)
		if ae, ok := apperr.As(err); !ok || ae.Code != "agent_install_running" {
			t.Errorf("%s was not refused: %v", a, err)
		}
	}
	if f.count(`SELECT count(*) FROM jobs`) != before {
		t.Fatal("a refused request left a job")
	}
	for _, a := range []string{"vm_start", "vm_pause", "vm_resume"} {
		if err := run(a, lcVM); err != nil {
			t.Errorf("%s ends nothing and must pass: %v", a, err)
		}
	}
	if err := run("vm_turn_off", uuid.NewString()); err != nil {
		t.Errorf("another VM: %v", err)
	}
	for _, q := range asked {
		if q == "hyperv.vm_start "+lcVM {
			t.Errorf("the guard was asked about a start")
		}
	}
}
