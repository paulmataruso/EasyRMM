package modules

import "testing"

// ADR-0107: the device RDP relay's module is known to the action catalog but has no toggle. Being outside Catalog is what
// keeps it off the settings page and makes the settings API refuse it (settings.go looks a module up in Catalog).
func TestRemoteHasNoToggle(t *testing.T) {
	if !Known(Remote) {
		t.Error("the catalog must accept actions of the remote module")
	}
	if _, ok := Lookup(Remote); ok {
		t.Error("the remote module is in Catalog, so it would get a toggle")
	}
	if _, ok := ForRole("remote"); ok {
		t.Error("a role offers the remote module")
	}
	for _, d := range Catalog {
		if d.Module == Remote {
			t.Error("Catalog lists the remote module")
		}
	}
	if PlatformOf(Remote) != "windows" {
		t.Errorf("platform %s", PlatformOf(Remote))
	}
}
