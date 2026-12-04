package jobs

import (
	"slices"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// Renaming a built-in account is always allowed: a valid new name needs only the accounts module, and it is passed to the
// script as rename-admin or rename-guest. The name is in the job's options, so in the audit row (hardening.go).
func TestRenameOptions(t *testing.T) {
	mk := func(modules []string, o WindowsHardeningOptions) Hardening {
		return Hardening{Platform: HardeningWindows, Mode: HardeningApply, Modules: modules, Options: HardeningOptions{WindowsHardeningOptions: o}}
	}
	ok := mk([]string{"accounts"}, WindowsHardeningOptions{RenameAdmin: "localadm1", RenameGuest: "Visitor 2"})
	f := apperr.Fields{}
	ok.validate(f)
	if f.Err() != nil {
		t.Fatal(f.Err())
	}
	args := ok.windowsArgs()
	if !slices.Contains(args, "rename-admin=localadm1") || !slices.Contains(args, "rename-guest=Visitor 2") {
		t.Errorf("args %q", args)
	}
	for name, h := range map[string]Hardening{
		"the old name":       mk([]string{"accounts"}, WindowsHardeningOptions{RenameAdmin: "Administrator"}),
		"a bad character":    mk([]string{"accounts"}, WindowsHardeningOptions{RenameGuest: "a;b"}),
		"too long":           mk([]string{"accounts"}, WindowsHardeningOptions{RenameAdmin: "abcdefghijklmnopqrstu"}),
		"without the module": mk([]string{"laps"}, WindowsHardeningOptions{RenameAdmin: "localadm1"}),
	} {
		f := apperr.Fields{}
		h.validate(f)
		if f.Err() == nil {
			t.Errorf("%s was accepted", name)
		}
	}
	if windowsSettingTier(windowsSettings[slices.IndexFunc(windowsSettings, func(s windowsSetting) bool { return s.ID == "accounts-rename-admin" })]) != tierWorkflow {
		t.Error("renaming is not tier 2")
	}
}
