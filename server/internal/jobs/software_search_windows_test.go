//go:build windows

package jobs

import (
	"encoding/json"
	"os/exec"
	"strings"
	"testing"
)

// TestSearchScriptOnWindows runs the whole search script as the agent would,
// against the computer's real Chocolatey and winget (the GitHub runner has both):
// a bad term is refused before any program runs; a real search answers one array.
func TestSearchScriptOnWindows(t *testing.T) {
	body := adminOnlyScript + searchWindowsScript
	for _, q := range []string{"a", "-v", "ab -c", "a;b", "$(id)x", "a`b", "a|b", "a'b", `a"b`, "a&b"} {
		for _, src := range []string{"choco", "winget"} {
			if code, out := runSoftwareScript(t, body, nil, src, q); code != 2 {
				t.Errorf("%s %q: exit %d, %s", src, q, code, out)
			}
		}
	}
	if code, _ := runSoftwareScript(t, body, nil, "apt", "jq"); code != 2 {
		t.Error("an unknown source ran")
	}
	if code, _ := runSoftwareScript(t, body, nil, "winget", "jq", "feed"); code != 2 {
		t.Error("a source name was taken for winget")
	}

	if _, err := exec.LookPath("choco.exe"); err != nil {
		t.Log("Chocolatey is not on this computer; its search is not run")
	} else {
		code, out := runSoftwareScript(t, body, nil, "choco", "7zip")
		t.Logf("choco 7zip: exit %d\n%.600s", code, out)
		if code != 0 {
			t.Fatalf("choco search: %d %s", code, out)
		}
		items := parsedOK(t, SearchChoco, strings.TrimSpace(out))
		if len(items) == 0 || items[0].ID != "7zip" || items[0].Version == "" {
			t.Fatalf("%+v", items)
		}
		// A source the computer does not have is refused, not passed on.
		if code, out := runSoftwareScript(t, body, nil, "choco", "7zip", "nosuchsource"); code != 2 || !strings.Contains(out, "no enabled Chocolatey source") {
			t.Errorf("unknown source: %d %s", code, out)
		}
		if code, out := runSoftwareScript(t, body, nil, "choco", "zzzqqqxx"); code != 0 || strings.TrimSpace(out) != "[]" {
			t.Errorf("no match: %d %q", code, out)
		}
		if code, out := runSoftwareScript(t, body, nil, "choco", "7zip", "chocolatey"); code != 0 {
			t.Errorf("the default source by name: %d %s", code, out)
		}
	}

	// winget as the runner's user: App Installer's folder is not readable and the
	// alias is a link, so the script may refuse (2) with its reason; where it
	// runs it must answer an array.
	code, out := runSoftwareScript(t, body, nil, "winget", "7zip")
	t.Logf("winget 7zip: exit %d\n%.600s", code, out)
	switch code {
	case 0:
		items := parsedOK(t, SearchWinget, strings.TrimSpace(out))
		if len(items) == 0 {
			t.Fatal("winget found nothing for 7zip")
		}
		var raw []map[string]any
		if err := json.Unmarshal([]byte(strings.TrimSpace(out)), &raw); err != nil {
			t.Fatal(err)
		}
	case 2:
		t.Log("winget cannot be run as this user; the parsers are proved on real output")
	default:
		t.Fatalf("winget search: %d %s", code, out)
	}
}
