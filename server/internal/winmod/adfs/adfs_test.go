package adfs

import (
	"os"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Every catalog entry's pin matches its script, every script file is in the
// catalog, and every action only reads (ADR-0137 has no writes).
func TestCatalog(t *testing.T) {
	c, err := winmod.NewCatalog(Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	files, err := os.ReadDir("scripts")
	if err != nil {
		t.Fatal(err)
	}
	for _, f := range files {
		name := "adfs." + strings.TrimSuffix(f.Name(), ".ps1")
		a, ok := c.Lookup(name)
		if !ok {
			t.Errorf("%s is not in the catalog", f.Name())
			continue
		}
		if agentproto.HashScript(a.Script) != a.ScriptSHA256 {
			t.Errorf("%s: pin does not match", name)
		}
		if a.Changes || a.Destructive || a.Credential || len(a.Params) != 0 {
			t.Errorf("%s must be a read with no parameters", name)
		}
	}
	if len(files) != len(c.Actions()) || len(pins) != len(files) {
		t.Errorf("%d scripts, %d actions, %d pins", len(files), len(c.Actions()), len(pins))
	}
}
