//go:build integration

package jobs

import (
	"encoding/json"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// WP-M1: Action.Platform and Action.Requires, through the real service and database.
func TestWinmodLinuxActionPlatformAndCapability(t *testing.T) {
	f := fwFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	cat, err := winmod.NewCatalog(winmodTestAction("defender.lnx_native", func(a *winmod.Action) {
		a.Shell = agentproto.ShellPowerShell // the platform override, not the shell, decides
		a.Platform, a.Requires = "linux", []string{agentproto.CapNativeLinuxSSH}
		a.Permission, a.Freshness = rbac.PermDefenderView, time.Hour
	}))
	if err != nil {
		t.Fatal(err)
	}
	f.svc.SetWinmod(cat, f.svc.gate, f.svc.sealer)
	win := f.winmodDevice("HQ-WIN", "windows")
	lnx := f.winmodDevice("HQ-LNX", "linux")
	in := WinmodInput{Action: "defender.lnx_native", Params: json.RawMessage(`{"name":"x"}`)}

	in.DeviceID = win
	_, err = f.svc.RunWinmod(f.ctx, admin, in)
	if e, ok := apperr.As(err); !ok || e.Kind != apperr.KindInvalid {
		t.Errorf("a Linux action on a Windows computer: %v", err)
	}
	// A Linux agent that lacks the capability is told to update; one that lists it is sent the job.
	in.DeviceID = lnx
	if _, err = f.svc.Poll(f.ctx, lnx, []string{agentproto.CapJobParams, agentproto.CapJobNative}); err != nil {
		t.Fatal(err)
	}
	if _, err = f.svc.RunWinmod(f.ctx, admin, in); err == nil {
		t.Error("an agent without native.linux_ssh.v1 must be refused")
	}
	if _, err = f.svc.Poll(f.ctx, lnx, []string{agentproto.CapJobParams, agentproto.CapJobNative, agentproto.CapNativeLinuxSSH}); err != nil {
		t.Fatal(err)
	}
	if _, err = f.svc.RunWinmod(f.ctx, admin, in); err != nil {
		t.Errorf("an agent that lists the capability: %v", err)
	}
}
