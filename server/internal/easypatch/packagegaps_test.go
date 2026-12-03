package easypatch

import (
	"strings"
	"testing"
)

func TestPackageGapsTellADebGapFromAnRpmGap(t *testing.T) {
	pkg := func(format, arch string) AgentPackage {
		return AgentPackage{Format: format, Architecture: arch, IsLatest: true, DownloadURL: "/x"}
	}
	groups := []PackageGap{
		{Platform: "linux", Arch: "amd64", Format: "deb", Devices: 3, Without: 3},
		{Platform: "linux", Arch: "amd64", Format: "rpm", Devices: 2, Without: 1},
		{Platform: "linux", Arch: "amd64", Format: "", Devices: 1, Without: 1},
		{Platform: "linux", Arch: "arm64", Format: "rpm", Devices: 1, Without: 1},
	}

	// The engine has the .rpm for x64 and nothing for arm64: only the Debian
	// computers (and none with an unknown family, which either serves) lack it.
	got := gapsOf(groups, []AgentPackage{pkg("rpm", "x64")})
	if len(got) != 2 || got[0].Format != "deb" || got[1].Arch != "arm64" {
		t.Fatalf("rpm only: %+v", got)
	}
	if !strings.Contains(got[0].Message, "Debian and Ubuntu Linux (.deb) amd64 (3 devices, 3 without") {
		t.Errorf("message: %q", got[0].Message)
	}

	// The engine has the .deb only: the Red Hat computers are the gap.
	got = gapsOf(groups[:3], []AgentPackage{pkg("deb", "x64")})
	if len(got) != 1 || got[0].Format != "rpm" || !strings.Contains(got[0].Message, "Red Hat and Fedora Linux (.rpm) amd64 (2 devices") {
		t.Fatalf("deb only: %+v", got)
	}

	// With both, there is no gap.
	if got = gapsOf(groups[:3], []AgentPackage{pkg("deb", "x64"), pkg("rpm", "x64")}); len(got) != 0 {
		t.Fatalf("both: %+v", got)
	}
}
