package inventory

import (
	"math"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestText(t *testing.T) {
	if got := Text("hello", 3); got != "hel" {
		t.Errorf("cut = %q", got)
	}
	if got := Text("  spaces  ", 100); got != "spaces" {
		t.Errorf("trim = %q", got)
	}
	if got := Text("bad\x00null", 100); got != "badnull" {
		t.Errorf("null = %q", got)
	}
	if got := Text("", 100); got != "" {
		t.Errorf("empty = %q", got)
	}
	if got := Text(strings.Repeat("a", 300), 200); len(got) != 200 {
		t.Errorf("long = %d", len(got))
	}
}

func TestValidMAC(t *testing.T) {
	if !validMAC("00:1a:2b:3c:4d:5e") {
		t.Error("valid MAC rejected")
	}
	if validMAC("00:1A:2B:3C:4D:5E") {
		t.Error("uppercase should fail")
	}
	if validMAC("00-1a-2b-3c-4d-5e") {
		t.Error("dashes should fail")
	}
	if validMAC("short") {
		t.Error("short should fail")
	}
	if validMAC("gg:1a:2b:3c:4d:5e") {
		t.Error("non-hex should fail")
	}
}

func TestAddresses(t *testing.T) {
	got := addresses([]string{"192.168.1.1", "not-an-ip", "::1", "  10.0.0.1  "})
	if len(got) != 3 {
		t.Fatalf("addresses = %v", got)
	}
}

func TestCount(t *testing.T) {
	if count(-5) != 0 {
		t.Error("negative")
	}
	if count(0) != 0 {
		t.Error("zero")
	}
	if count(100) != 100 {
		t.Error("normal")
	}
}

func TestBounded(t *testing.T) {
	if bounded(50, 100) != 50 {
		t.Error("normal")
	}
	if bounded(-1, 100) != 0 {
		t.Error("negative")
	}
	if bounded(math.NaN(), 100) != 0 {
		t.Error("NaN")
	}
	if bounded(200, 100) != 100 {
		t.Error("over limit")
	}
}

func TestPercent(t *testing.T) {
	if percent(0, 0) != 0 {
		t.Error("zero total")
	}
	if percent(50, 100) != 50 {
		t.Errorf("50/100 = %f", percent(50, 100))
	}
	if percent(200, 100) != 100 {
		t.Error("over 100%")
	}
}

func TestDiskIdentity(t *testing.T) {
	name, model, serial := DiskIdentity("sda", "Samsung 980 Pro", "S123")
	if name != "sda" || model != "Samsung 980 Pro" || serial != "S123" {
		t.Errorf("got %q %q %q", name, model, serial)
	}
	name2, _, _ := DiskIdentity("", "m", "s")
	if name2 != "" {
		t.Errorf("empty name = %q", name2)
	}
}

func TestFirmware(t *testing.T) {
	if firmware(nil) != nil {
		t.Error("nil should return nil")
	}
	got := firmware(&agentproto.TextFact{State: agentproto.FactRead, Value: "1.0"})
	if got == nil || got.State != agentproto.FactRead || got.Value != "1.0" {
		t.Errorf("read = %+v", got)
	}
	got2 := firmware(&agentproto.TextFact{State: "bogus", Value: "x"})
	if got2 == nil || got2.State != agentproto.FactUnknown {
		t.Errorf("bogus = %+v", got2)
	}
}

func TestPowerShell7(t *testing.T) {
	usable, blocked := powerShell7(nil)
	if usable != nil || blocked != nil {
		t.Error("nil should return nil, nil")
	}
	usable2, _ := powerShell7([]agentproto.PowerShellInstall{
		{Edition: agentproto.EditionCore, Usable: true, Path: "/usr/bin/pwsh"},
	})
	if usable2 == nil || !*usable2 {
		t.Error("usable pwsh7 not found")
	}
	usable3, blocked3 := powerShell7([]agentproto.PowerShellInstall{
		{Edition: agentproto.EditionCore, Blocked: true, Reason: "execution policy", Path: "/usr/bin/pwsh"},
	})
	if usable3 == nil || *usable3 {
		t.Error("blocked should not be usable")
	}
	if blocked3 == nil || *blocked3 != "execution policy" {
		t.Errorf("blocked reason = %v", blocked3)
	}
}

func TestCleanPowerShell(t *testing.T) {
	if cleanPowerShell(nil) != nil {
		t.Error("nil should return nil")
	}
	got := cleanPowerShell([]agentproto.PowerShellInstall{
		{Edition: agentproto.EditionDesktop, Version: "5.1", Path: "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"},
		{Edition: agentproto.EditionCore, Version: "7.4", Path: "/usr/bin/pwsh", Usable: true, Arch: agentproto.ArchX64},
		{Edition: "unknown", Version: "0", Path: "/bad"},
		{Edition: agentproto.EditionCore, Version: "7.4", Path: ""},
	})
	if len(got) != 2 {
		t.Fatalf("expected 2, got %d: %+v", len(got), got)
	}
	if got[0].Edition != agentproto.EditionDesktop || got[1].Edition != agentproto.EditionCore {
		t.Errorf("editions = %q, %q", got[0].Edition, got[1].Edition)
	}
}

func TestCleanInventory(t *testing.T) {
	in := agentproto.Inventory{
		System: agentproto.SystemInfo{Manufacturer: "Dell"},
		CPU:    agentproto.CPUInfo{Cores: 4},
		Memory: 16 << 30,
		OS:     agentproto.OSInfo{Name: "Windows"},
		Disks:  []agentproto.Disk{{Name: "sda", SizeBytes: 100 << 30, Kind: "nvme"}},
		Interfaces: []agentproto.Interface{
			{Name: "eth0", MAC: "00:1a:2b:3c:4d:5e", Addresses: []string{"192.168.1.1/24"}, Up: true},
		},
		Gateways:       []string{"192.168.1.1"},
		DNS:            []string{"8.8.8.8"},
		PackageManager: "dpkg",
		Packages:       []agentproto.Package{{Name: "git", Version: "2.0"}},
	}
	out := cleanInventory(in)
	if out.System.Manufacturer != "Dell" {
		t.Errorf("manufacturer = %q", out.System.Manufacturer)
	}
	if out.CPU.Cores != 4 {
		t.Errorf("cores = %d", out.CPU.Cores)
	}
	if len(out.Disks) != 1 || out.Disks[0].Kind != "nvme" {
		t.Errorf("disks = %+v", out.Disks)
	}
	if len(out.Interfaces) != 1 || out.Interfaces[0].MAC != "00:1a:2b:3c:4d:5e" {
		t.Errorf("interfaces = %+v", out.Interfaces)
	}
	if out.PackageManager != "dpkg" {
		t.Errorf("pkgmgr = %q", out.PackageManager)
	}
	if len(out.Packages) != 1 {
		t.Errorf("packages = %+v", out.Packages)
	}
}

func TestCleanInventoryBadDiskKind(t *testing.T) {
	in := agentproto.Inventory{
		Disks: []agentproto.Disk{{Name: "sda", Kind: "laser"}},
	}
	out := cleanInventory(in)
	if len(out.Disks) != 1 || out.Disks[0].Kind != "" {
		t.Errorf("bad kind = %+v", out.Disks)
	}
}

func TestCleanInventoryBadPackageManager(t *testing.T) {
	in := agentproto.Inventory{PackageManager: "nope"}
	out := cleanInventory(in)
	if out.PackageManager != "" {
		t.Errorf("bad pkgmgr = %q", out.PackageManager)
	}
}

func TestCleanMetrics(t *testing.T) {
	m := cleanMetrics(agentproto.Metrics{
		CPUPercent:  50,
		MemoryTotal: 16 << 30,
		MemoryUsed:  8 << 30,
		Load1:       1.5,
		Processes:   100,
		Filesystems: []agentproto.Filesystem{{Mount: "/", TotalBytes: 100 << 30, UsedBytes: 50 << 30}},
	})
	if m.CPUPercent != 50 || m.Processes != 100 {
		t.Errorf("metrics = %+v", m)
	}
	if len(m.Filesystems) != 1 {
		t.Errorf("filesystems = %+v", m.Filesystems)
	}
}

func TestCleanMetricsClamps(t *testing.T) {
	m := cleanMetrics(agentproto.Metrics{
		CPUPercent: 200,
		Load1:      -1,
	})
	if m.CPUPercent != 100 {
		t.Errorf("CPUPercent = %f", m.CPUPercent)
	}
	if m.Load1 != 0 {
		t.Errorf("Load1 = %f", m.Load1)
	}
}

func TestOptional(t *testing.T) {
	got := optional("hello", true)
	if got == nil || *got != "hello" {
		t.Error("ok=true")
	}
	if optional("x", false) != nil {
		t.Error("ok=false should be nil")
	}
}

func TestNonNil(t *testing.T) {
	var s []string
	got := nonNil(s)
	if got == nil {
		t.Error("nonNil(nil) should return non-nil empty slice")
	}
	if len(got) != 0 {
		t.Error("nonNil(nil) should be empty")
	}
}
