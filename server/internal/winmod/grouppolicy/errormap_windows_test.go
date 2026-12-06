//go:build windows

package grouppolicy

import (
	"bytes"
	"context"
	"encoding/json"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// TestStopForErrorMappingOnWindows runs the shared library's Stop-ForError in Windows PowerShell on real exceptions.
func TestStopForErrorMappingOnWindows(t *testing.T) {
	full := scriptText(t, "admx_manifest")
	cut := strings.Index(full, "\ntry {\n")
	if cut < 0 {
		t.Fatal("no body in the script")
	}
	lib := full[:cut]
	long := strings.Repeat("x", 500)
	for _, tc := range []struct{ name, code, body, has string }{
		{"missing path", "path_missing", `Get-ChildItem -LiteralPath 'C:\easyrmm-no-such-folder\PolicyDefinitions' -ErrorAction Stop`, "easyrmm-no-such-folder"},
		{"missing GPO", "not_found", `throw (New-Object System.ArgumentException "The GPO 'Nope' was not found.")`, "The GPO 'Nope' was not found."},
		{"missing container", "not_found", `throw 'Cannot find an object with identity: OU=Nope'`, "OU=Nope"},
		{"other does-not-exist", "command_failed", `throw 'The thing does not exist'`, "The thing does not exist"},
		{"denied", "access_denied", `throw 'Access is denied'`, "Access is denied"},
		{"long message clipped", "command_failed", `throw '` + long + `'`, strings.Repeat("x", 300)},
	} {
		script := lib + "\ntry {\n" + tc.body + "\n} catch {\n    Stop-ForError $_\n}\n"
		file := filepath.Join(t.TempDir(), "m.ps1")
		if err := writeScript(file, script); err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
		cmd := exec.CommandContext(ctx, "powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", file)
		cmd.Stdin = strings.NewReader(`{}`)
		var out, errOut bytes.Buffer
		cmd.Stdout, cmd.Stderr = &out, &errOut
		err := cmd.Run()
		cancel()
		if err != nil {
			t.Fatalf("%s: %v\n%s\n%s", tc.name, err, out.String(), errOut.String())
		}
		_, js, _ := strings.Cut(out.String(), "EASYRMM-WINMOD-RESULT-V1 ")
		var res struct {
			OK    bool `json:"ok"`
			Error struct{ Code, Message string }
		}
		if err := json.Unmarshal([]byte(strings.TrimSpace(js)), &res); err != nil {
			t.Fatalf("%s: %v\n%s", tc.name, err, out.String())
		}
		if res.OK || res.Error.Code != tc.code || !strings.Contains(res.Error.Message, tc.has) {
			t.Errorf("%s: got %q %q, want %s containing %q", tc.name, res.Error.Code, res.Error.Message, tc.code, tc.has)
		}
		if tc.name == "long message clipped" && strings.Contains(res.Error.Message, strings.Repeat("x", 301)) {
			t.Errorf("the cause is not clipped to 300 characters")
		}
	}
}
