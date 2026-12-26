package adlds

import (
	"os"
	"os/exec"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/realtest"
)

// The catalog builds, its pin matches, every script is in it, and the one action only reads.
func TestCatalog(t *testing.T) {
	c, err := winmod.NewCatalog(Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	files, err := os.ReadDir("scripts")
	if err != nil || len(files) != len(c.Actions()) || len(pins) != len(files) {
		t.Fatalf("%d scripts, %d actions, %d pins: %v", len(files), len(c.Actions()), len(pins), err)
	}
	for _, a := range c.Actions() {
		if agentproto.HashScript(a.Script) != a.ScriptSHA256 {
			t.Errorf("%s: run gen.sh and review pins.go", a.Name)
		}
		if !a.IsPlainRead() || a.Permission != "adlds.view" {
			t.Errorf("%s: this module only reads", a.Name)
		}
	}
}

// The committed scripts and pins are what gen.sh builds from src/.
func TestScriptsAreBuiltFromSrc(t *testing.T) {
	built := map[string][]byte{}
	for _, a := range []string{"scripts/instance_list.ps1", "pins.go"} {
		b, err := os.ReadFile(a) //nolint:gosec // this package's own files
		if err != nil {
			t.Fatal(err)
		}
		built[a] = b
	}
	if out, err := exec.Command("bash", "./gen.sh").CombinedOutput(); err != nil { //nolint:gosec // G204: this folder's own script
		t.Skipf("gen.sh needs bash and sha256sum: %v\n%s", err, out)
	}
	for name, was := range built {
		now, err := os.ReadFile(name) //nolint:gosec // this package's own files
		if err != nil || string(now) != string(was) {
			t.Errorf("%s differs from src/: run gen.sh and review pins.go (%v)", name, err)
		}
	}
}

// Every output of a real Windows Server 2025 computer in testdata/real is still read by the action that printed it.
func TestRealOutputs(t *testing.T) {
	realtest.Parse(t, "adlds", Actions())
}
