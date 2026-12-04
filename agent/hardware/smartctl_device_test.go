package hardware

import "testing"

// smartctl is given a device name only in its own forms, never one made of
// what the inventory said without a check.
func TestSmartctlDevice(t *testing.T) {
	for _, c := range []struct{ goos, name, want string }{
		{"linux", "sdb", "/dev/sdb"},
		{"linux", "nvme0n1", "/dev/nvme0n1"},
		{"linux", "-oops", ""},
		{"linux", "PhysicalDrive1", ""},
		{"windows", "PhysicalDrive1", "/dev/pd1"},
		{"windows", "PhysicalDrive12", "/dev/pd12"},
		{"windows", "PhysicalDrive", ""},
		{"windows", "PhysicalDrive1 /x", ""},
		{"windows", "PhysicalDrive1234", ""},
		{"windows", "sdb", ""},
		{"windows", "-h", ""},
	} {
		if got := smartctlDevice(c.goos, c.name); got != c.want {
			t.Errorf("%s %q: %q, want %q", c.goos, c.name, got, c.want)
		}
	}
}
