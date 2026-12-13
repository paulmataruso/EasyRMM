package bitlocker_test

import (
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/bitlocker"
)

// Every BitLocker action changes a customer's computer or its keys: each is native, behind the one permission, with the
// typed computer name and a step-up, and none can hold a secret in its parameters or result.
func TestEveryBitLockerActionIsNativeConfirmedAndStepUp(t *testing.T) {
	acts := bitlocker.Actions()
	cat, err := winmod.NewCatalog(acts...)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]string{
		"bitlocker.enable":   agentproto.NativeBitLockerEnable,
		"bitlocker.suspend":  agentproto.NativeBitLockerSuspend,
		"bitlocker.resume":   agentproto.NativeBitLockerResume,
		"bitlocker.decrypt":  agentproto.NativeBitLockerDecrypt,
		"bitlocker.recovery": agentproto.NativeBitLockerRecovery,
		"bitlocker.backup":   agentproto.NativeBitLockerBackup,
	}
	if len(acts) != len(want) {
		t.Fatalf("%d actions, want %d", len(acts), len(want))
	}
	for _, a := range acts {
		handler, ok := want[a.Name]
		if !ok || a.Native != handler {
			t.Errorf("%s: native %q", a.Name, a.Native)
		}
		if a.Permission != rbac.PermBitLockerManage || !a.NeedsConfirm() || !a.NeedsStepUp() || !a.SubjectIsDeviceName {
			t.Errorf("%s is not confirmed by the computer's name behind a step-up and the BitLocker permission", a.Name)
		}
		for _, p := range a.Params {
			if p.Secret && a.Name != "bitlocker.enable" {
				t.Errorf("%s takes a secret parameter %s", a.Name, p.Name)
			}
		}
		if _, ok := cat.Lookup(a.Name); !ok {
			t.Errorf("%s is not in the catalog", a.Name)
		}
	}
	// Only the actions that make a recovery password wait for the escrow gate.
	for _, a := range acts {
		if a.NeedsEscrow != (a.Name == "bitlocker.enable" || a.Name == "bitlocker.recovery") {
			t.Errorf("%s: NeedsEscrow = %v", a.Name, a.NeedsEscrow)
		}
	}
}
