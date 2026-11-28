package agents

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// A DEB beside the builds is a package, not a build: nothing updates to it,
// but it is served and summed (ADR-0056).
func TestBuildsPackages(t *testing.T) {
	dir := t.TempDir()
	for name, body := range map[string]string{
		"easyrmm-agent-linux-amd64":          "aa",
		"easyrmm-agent_1.2.3~rc.1_amd64.deb": "deb-amd64",
		"easyrmm-agent_1.2.3~rc.1_arm64.deb": "deb-arm64",
		"easyrmm-agent_1.2.3_riscv64.deb":    "ignored",
		"other_1.2.3_amd64.deb":              "ignored",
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
	if len(pk) != 2 || pk[0].Arch != "amd64" || pk[0].Kind != "deb" || pk[0].Version != "1.2.3~rc.1" || pk[0].Size != 9 || pk[1].Arch != "arm64" {
		t.Fatalf("packages = %+v", pk)
	}
	f, p, err := b.OpenPackage(pk[0].File)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(f)
	_ = f.Close()
	if string(body) != "deb-amd64" || p.ModTime().IsZero() {
		t.Errorf("open = %q %+v", body, p)
	}
	if _, _, err := b.OpenPackage("easyrmm-agent-linux-amd64"); err == nil {
		t.Error("a build was opened as a package")
	}
	if !strings.Contains(b.Checksums(), pk[1].SHA256+"  "+pk[1].File+"\n") {
		t.Errorf("checksums = %q", b.Checksums())
	}
	if _, _, ok := agentproto.DebFile("easyrmm-agent_1.2.3_amd64.deb"); !ok {
		t.Error("a DEB's name was not parsed")
	}
}
