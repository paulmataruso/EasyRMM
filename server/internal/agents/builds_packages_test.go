package agents

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// A DEB or RPM beside the builds is a package, not a build: nothing updates to
// it, but it is served and summed (ADR-0056).
func TestBuildsPackages(t *testing.T) {
	dir := t.TempDir()
	for name, body := range map[string]string{
		"easyrmm-agent-linux-amd64":                "aa",
		"easyrmm-agent_1.2.3~rc.1_amd64.deb":      "deb-amd64",
		"easyrmm-agent_1.2.3~rc.1_arm64.deb":      "deb-arm64",
		"easyrmm-agent_1.2.3_riscv64.deb":         "ignored",
		"other_1.2.3_amd64.deb":                   "ignored",
		"easyrmm-agent-1.2.3~edge.4-1.x86_64.rpm": "rpm-x",
		"easyrmm-agent-1.2.3-1.aarch64.rpm":       "rpm-a",
		"easyrmm-agent-1.2.3-1.i686.rpm":          "unsupported: ignored",
		"other-1.2.3-1.x86_64.rpm":                "ignored",
		"easyrmm-agent-1.2.3-x64.msi":             "msi-x",
		"easyrmm-agent-1.2.3-rc.1-arm64.msi":      "msi-a",
		"easyrmm-agent-1.2.3-x86.msi":             "unsupported: ignored",
	} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	b, err := LoadBuilds(dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(b.List()) != 1 {
		t.Errorf("builds = %+v: a package is no build", b.List())
	}
	pk := b.Packages()
	// Expect 6 packages: 2 DEBs + 2 RPMs + 2 MSIs, sorted by file name.
	if len(pk) != 6 {
		t.Fatalf("packages = %+v, want 6", pk)
	}
	var debs, rpms, msis []Package
	for _, p := range pk {
		switch p.Kind {
		case "deb":
			debs = append(debs, p)
		case "rpm":
			rpms = append(rpms, p)
		case "msi":
			msis = append(msis, p)
		}
	}
	if len(debs) != 2 || debs[0].Arch != "amd64" || debs[0].Version != "1.2.3~rc.1" {
		t.Errorf("debs = %+v", debs)
	}
	if len(rpms) != 2 {
		t.Fatalf("rpms = %+v", rpms)
	}
	if len(msis) != 2 {
		t.Fatalf("msis = %+v, want 2", msis)
	}
	// MSI arch and version.
	msiARM := msis[0]
	msiX64 := msis[1]
	if msiARM.Arch == "x64" {
		msiARM, msiX64 = msiX64, msiARM
	}
	if msiARM.Arch != "arm64" || msiARM.Version != "1.2.3-rc.1" || msiX64.Arch != "x64" || msiX64.Version != "1.2.3" {
		t.Errorf("msi packages = %+v %+v", msiARM, msiX64)
	}
	// RPM edge detection.
	edgeRPM := rpms[0]
	releaseRPM := rpms[1]
	if edgeRPM.Arch == "aarch64" {
		edgeRPM, releaseRPM = releaseRPM, edgeRPM
	}
	if !edgeRPM.Edge || edgeRPM.Arch != "x86_64" || edgeRPM.Version != "1.2.3~edge.4" {
		t.Errorf("edge rpm = %+v", edgeRPM)
	}
	if releaseRPM.Edge || releaseRPM.Arch != "aarch64" {
		t.Errorf("release rpm = %+v", releaseRPM)
	}
	// Open a DEB.
	f, p, err := b.OpenPackage(debs[0].File)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(f)
	_ = f.Close()
	if string(body) != "deb-amd64" || p.ModTime().IsZero() {
		t.Errorf("open deb = %q %+v", body, p)
	}
	// Open an RPM.
	f2, p2, err := b.OpenPackage(releaseRPM.File)
	if err != nil {
		t.Fatal(err)
	}
	body2, _ := io.ReadAll(f2)
	_ = f2.Close()
	if string(body2) != "rpm-a" || p2.Size != 5 {
		t.Errorf("open rpm = %q %+v", body2, p2)
	}
	// A build is not a package.
	if _, _, err := b.OpenPackage("easyrmm-agent-linux-amd64"); err == nil {
		t.Error("a build was opened as a package")
	}
	// Checksums include both.
	sums := b.Checksums()
	if !strings.Contains(sums, debs[1].SHA256+"  "+debs[1].File+"\n") {
		t.Errorf("checksums missing DEB: %q", sums)
	}
	if !strings.Contains(sums, releaseRPM.SHA256+"  "+releaseRPM.File+"\n") {
		t.Errorf("checksums missing RPM: %q", sums)
	}
	// agentproto parsers.
	if _, _, ok := agentproto.DebFile("easyrmm-agent_1.2.3_amd64.deb"); !ok {
		t.Error("DebFile did not parse a DEB name")
	}
	if _, _, ok := agentproto.RpmFile("easyrmm-agent-1.2.3-1.x86_64.rpm"); !ok {
		t.Error("RpmFile did not parse an RPM name")
	}
	if _, _, ok := agentproto.MsiFile("easyrmm-agent-1.2.3-x64.msi"); !ok {
		t.Error("MsiFile did not parse an MSI name")
	}
}
