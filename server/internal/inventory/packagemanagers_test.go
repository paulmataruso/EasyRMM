package inventory

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestCleanPackageManagers(t *testing.T) {
	if cleanPackageManagers(nil) != nil {
		t.Fatal("an agent that does not look became a report")
	}
	got := cleanPackageManagers(&agentproto.PackageManagers{
		CheckedAt: "2026-12-10T06:00:00+02:00",
		// OK for a program that is not there is not OK.
		Winget: agentproto.ManagerState{Present: false, OK: true, Version: "1.0", Reason: "x"},
		Choco:  agentproto.ManagerState{Present: true, OK: false, Version: "2.7.5\x00", Reason: "  " + strings.Repeat("é", 500) + "\n"},
	})
	if got.Winget.OK || got.CheckedAt != "2026-12-10T04:00:00Z" {
		t.Fatalf("%+v", got)
	}
	if got.Choco.Version != "2.7.5" || len([]rune(got.Choco.Reason)) != agentproto.MaxManagerText || strings.ContainsAny(got.Choco.Reason, "\n\x00") {
		t.Fatalf("%q %q", got.Choco.Version, got.Choco.Reason)
	}
	ok := cleanPackageManagers(&agentproto.PackageManagers{CheckedAt: "yesterday", Winget: agentproto.ManagerState{Present: true, OK: true, Reason: "ignored"}})
	if !ok.Winget.OK || ok.Winget.Reason != "" || ok.CheckedAt != "" {
		t.Fatalf("%+v", ok)
	}
}
