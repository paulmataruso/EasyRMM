package meshcentral

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// The start script's preload makes MeshCentral ignore a signed-in users list
// of more than 500 entries (an agent that adds one on every report made a
// device record 0.7 MB, rewritten every few seconds). It is run here against a
// stand-in for MeshCentral's common.js.
func TestStartScriptUserListGuard(t *testing.T) {
	node, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node is not installed")
	}
	script, err := os.ReadFile("../../../docker/meshcentral/start.sh")
	if err != nil {
		t.Fatal(err)
	}
	_, rest, ok := strings.Cut(string(script), "<<'JS'\n")
	body, _, ok2 := strings.Cut(rest, "\nJS\n")
	if !ok || !ok2 {
		t.Fatal("no preload in start.sh")
	}
	dir := t.TempDir()
	guard := filepath.Join(dir, "guard.js")
	main := filepath.Join(dir, "main.js")
	files := map[string]string{
		guard:                           body,
		filepath.Join(dir, "common.js"): `module.exports.validateStrArray = function (a) { return Array.isArray(a) && a.every(x => typeof x == 'string'); };`,
		main: `const c = require('./common.js');
const dup = new Array(24000).fill('a');
const okDup = c.validateStrArray(dup);
const many = Array.from({length: 600}, (_, i) => 'u' + i);
const okMany = c.validateStrArray(many);
const short = ['b', 'b', 'a'];
const okShort = c.validateStrArray(short);
const mixed = ['x', 'y'].concat(new Array(100).fill('y'), ['x', 'z']);
c.validateStrArray(mixed);
const out = [okDup, dup.length, okMany, okShort, short.length, mixed.join(), c.validateStrArray([1]), c.validateStrArray(null)];
console.log(JSON.stringify(out));`,
	}
	for f, c := range files {
		if err := os.WriteFile(f, []byte(c), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	out, err := exec.Command(node, "--require", guard, main).CombinedOutput() //nolint:gosec // files in a temp dir
	if err != nil {
		t.Fatalf("%v\n%s", err, out)
	}
	if got := strings.TrimSpace(string(out)); got != `[true,1,false,true,3,"x,y,z",false,false]` {
		t.Errorf("results = %s", got)
	}
}
