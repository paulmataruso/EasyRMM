package adrms

import (
	"os"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Every pin matches its script, every script is in the catalog, and the module only reads (ADR-0140).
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
		if _, ok := c.Lookup("ad_rms." + strings.TrimSuffix(f.Name(), ".ps1")); !ok {
			t.Errorf("%s is not in the catalog", f.Name())
		}
	}
	if len(files) != len(c.Actions()) || len(pins) != len(files) {
		t.Errorf("%d scripts, %d actions, %d pins", len(files), len(c.Actions()), len(pins))
	}
	for _, a := range c.Actions() {
		if agentproto.HashScript(a.Script) != a.ScriptSHA256 {
			t.Errorf("%s: pin does not match", a.Name)
		}
		if a.Changes || a.Destructive || a.Confirm || a.Permission != rbac.PermADRMSView {
			t.Errorf("%s: AD RMS is read-only", a.Name)
		}
	}
}

// The script reads and never changes: no cmdlet that would write the server appears in it.
func TestScriptOnlyReads(t *testing.T) {
	src := script("status")
	for _, verb := range []string{"Set-", "Remove-", "Install-", "Uninstall-", "Update-", "Start-", "Stop-Service", "Restart-", "Import-Rms", "Export-Rms", "New-Item", "Clear-"} {
		for _, line := range strings.Split(src, "\n") {
			// Set-StrictMode is the one Set- cmdlet: it changes the script's own session.
			if strings.Contains(line, verb) && !strings.HasPrefix(line, "Set-StrictMode") {
				t.Errorf("%s in: %s", verb, line)
			}
		}
	}
}
