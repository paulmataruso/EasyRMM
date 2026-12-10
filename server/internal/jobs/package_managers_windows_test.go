//go:build windows

package jobs

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// TestEnsureManagersScriptOnWindows runs the whole step as the agent would, on
// the runner (which has winget and Chocolatey): both are found and verified,
// nothing is installed, and the report the agent reads is written, with only
// the fields the agent expects. ProgramData is a temporary folder, so the
// runner's own folders are not written.
func TestEnsureManagersScriptOnWindows(t *testing.T) {
	pd := t.TempDir()
	// The machine's ChocolateyInstall (the runner has one) still points at the real Chocolatey.
	code, out := runSoftwareScript(t, adminOnlyScript+ensureManagersScript, []string{"ProgramData=" + pd})
	t.Logf("exit %d\n%.1500s", code, out)
	if code != 0 && code != 1 {
		t.Fatalf("exit %d", code)
	}
	b, err := os.ReadFile(filepath.Join(pd, "EasyRMM", "package-managers.json"))
	if err != nil {
		t.Fatalf("no report: %v\n%s", err, out)
	}
	type manager struct {
		OK      bool   `json:"ok"`
		Version string `json:"version"`
		Reason  string `json:"reason"`
	}
	var rep struct {
		CheckedAt string  `json:"checkedAt"`
		Winget    manager `json:"winget"`
		Choco     manager `json:"choco"`
	}
	dec := json.NewDecoder(strings.NewReader(strings.TrimPrefix(string(b), "\xef\xbb\xbf")))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&rep); err != nil {
		t.Fatalf("the report is not the agent's shape: %v\n%s", err, b)
	}
	if !strings.HasSuffix(rep.CheckedAt, "Z") {
		t.Fatalf("checkedAt = %q", rep.CheckedAt)
	}
	for name, m := range map[string]manager{"winget": rep.Winget, "choco": rep.Choco} {
		if m.OK && m.Reason != "" || !m.OK && m.Reason == "" {
			t.Errorf("%s: %+v (a manager that works has no reason; one that does not has one)", name, m)
		}
	}
	// The exit code and the report agree.
	if (code == 0) != (rep.Winget.OK && rep.Choco.OK) {
		t.Fatalf("exit %d with winget %v and choco %v", code, rep.Winget.OK, rep.Choco.OK)
	}
	t.Logf("winget: %+v choco: %+v", rep.Winget, rep.Choco)
}
