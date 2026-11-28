package inventory

import (
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestHardwareFieldsShowRAMChange(t *testing.T) {
	a := hardwareFields(agentproto.Inventory{Memory: 16 << 30})
	b := hardwareFields(agentproto.Inventory{Memory: 32 << 30})
	if a["RAM"] != "16 GB" || b["RAM"] != "32 GB" {
		t.Fatalf("RAM = %q, %q", a["RAM"], b["RAM"])
	}
}

func TestPackageFieldsKeyByNameAndArch(t *testing.T) {
	f := packageFields([]agentproto.Package{{Name: "git", Version: "2.1", Arch: "amd64"}, {Name: "vim", Version: "9"}})
	if f["git (amd64)"] != "2.1" || f["vim"] != "9" {
		t.Fatalf("fields = %v", f)
	}
}

func TestSortedKeysUnion(t *testing.T) {
	got := sortedKeys(map[string]string{"b": "1", "a": "1"}, map[string]string{"b": "2", "c": "2"})
	if len(got) != 3 || got[0] != "a" || got[1] != "b" || got[2] != "c" {
		t.Fatalf("keys = %v", got)
	}
}
