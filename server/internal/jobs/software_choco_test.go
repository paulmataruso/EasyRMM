package jobs

import (
	"strings"
	"testing"
)

// Chocolatey's uninstall of a metapackage leaves its dependency (7zip left 7zip.install behind).
func TestChocolateyUninstallRemovesDependencies(t *testing.T) {
	var line string
	for _, l := range strings.Split(chocolateyScript, "\n") {
		if strings.Contains(l, "'uninstall' {") && strings.Contains(l, "$argv") {
			line = l
		}
	}
	if !strings.Contains(line, "--remove-dependencies") {
		t.Fatalf("uninstall line lacks --remove-dependencies: %q", line)
	}
}
