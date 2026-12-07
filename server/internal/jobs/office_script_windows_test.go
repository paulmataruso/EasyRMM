//go:build windows

package jobs

import (
	"encoding/base64"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// TestOfficeScriptOnWindows runs every case in Windows PowerShell 5.1, the
// interpreter the agent runs the script in.
func TestOfficeScriptOnWindows(t *testing.T) {
	runOfficeCases(t, windowsPowerShell())
}

// TestOfficeSignatureOnWindows checks the Office Deployment Tool rule
// (Test-OfficeSignature) on real files: a file signed by Microsoft
// Corporation passes; the same file with one byte changed, a Windows file
// signed by Microsoft Windows, and an unsigned program do not.
func TestOfficeSignatureOnWindows(t *testing.T) {
	signed := filepath.Join(os.Getenv("ProgramFiles"), `PowerShell\7\pwsh.exe`)
	if _, err := os.Stat(signed); err != nil {
		t.Skip("no program signed by Microsoft Corporation on this computer (PowerShell 7 is the one the runner has)")
	}
	dir := t.TempDir()
	tampered := filepath.Join(dir, "tampered.exe")
	b, err := os.ReadFile(signed)
	if err != nil {
		t.Fatal(err)
	}
	b[0x600] ^= 0xFF
	if err := os.WriteFile(tampered, b, 0o600); err != nil {
		t.Fatal(err)
	}
	unsigned := filepath.Join(dir, "unsigned.exe")
	src := filepath.Join(dir, "main.go")
	if err := os.WriteFile(src, []byte("package main\n\nfunc main() {}\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	build := exec.Command("go", "build", "-o", unsigned, src)
	build.Dir = dir
	build.Env = append(os.Environ(), "GOFLAGS=")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("go build: %v %s", err, out)
	}
	notepad := filepath.Join(os.Getenv("SystemRoot"), `System32\notepad.exe`)
	snippet := "Case 'signed' $(Test-OfficeSignature " + psq(signed) + ")\n" +
		"Case 'tampered' $(Test-OfficeSignature " + psq(tampered) + ")\n" +
		"Case 'windows' $(Test-OfficeSignature " + psq(notepad) + ")\n" +
		"Case 'unsigned' $(Test-OfficeSignature " + psq(unsigned) + ")\n"
	got := officePwsh(t, windowsPowerShell(), snippet)
	if got["signed"] != "" {
		t.Errorf("a file signed by Microsoft Corporation was refused: %q", got["signed"])
	}
	for name, want := range map[string]string{"tampered": "signature:", "windows": "signature:", "unsigned": "signature: NotSigned"} {
		if !strings.HasPrefix(got[name], want) {
			t.Errorf("%s: got %q, want it to start with %q", name, got[name], want)
		}
	}
}

// TestOfficeFactsOnWindows reads this computer the way an install does.
func TestOfficeFactsOnWindows(t *testing.T) {
	got := officePwsh(t, windowsPowerShell(), "$f = Get-OfficeFacts\n"+
		"Case 'build' $f.Os.Build\nCase 'arch' $f.Os.Arch\nCase 'free' ($f.FreeGB -gt 0)\nCase 'c2r' ($null -eq $f.C2R)\n"+
		"Case 'support' $((Test-OfficeSupport 'ltsc2024' $f.Os '64').Allowed)\n")
	if got["build"] < "17763" || got["arch"] == "" || got["free"] != "True" {
		t.Errorf("facts: %v", got)
	}
	t.Logf("this computer: %v", got)
}

// TestOfficeMainOnWindows runs the whole script on requests that must be
// refused before anything is downloaded or changed: exit 2 with a reason.
func TestOfficeMainOnWindows(t *testing.T) {
	body := adminOnlyScript + officeScript
	for _, c := range []struct{ name, arg, says string }{
		{"hostile KMS host as JSON", officeReq(func(m map[string]any) { officeAct(m, "kms", `a"><Property`, 1688) }), "KMS host"},
		{"hostile KMS host as base64", base64.StdEncoding.EncodeToString([]byte(officeReq(func(m map[string]any) { officeAct(m, "kms", "-evil", 1688) }))), "KMS host"},
		{"licence not accepted", base64.StdEncoding.EncodeToString([]byte(officeReq(func(m map[string]any) { m["acceptEula"] = false }))), "licence terms"},
		// The lifecycle actions are refused the same way, before they touch anything.
		{"update without licence as base64", base64.StdEncoding.EncodeToString([]byte(officeReq(func(m map[string]any) { m["action"], m["acceptEula"] = "update", false }))), "licence terms"},
		{"change channel without a channel as base64", base64.StdEncoding.EncodeToString([]byte(officeReq(func(m map[string]any) { m["action"], m["channel"] = "change_channel", "" }))), "Choose the channel"},
		{"uninstall with a hostile product as JSON", officeReq(func(m map[string]any) { m["action"], m["products"] = "uninstall", []string{`x"><Remove`} }), "not one EasyRMM knows"},
		{"unknown tool source", base64.StdEncoding.EncodeToString([]byte(officeReq(func(m map[string]any) { m["odtSource"] = "evil" }))), "tool source is not valid"},
		{"no argument", " ", "request is missing"},
		{"not JSON", "@@@", "neither JSON nor base64"},
	} {
		code, out := runSoftwareScript(t, body, nil, c.arg)
		if code != 2 || !strings.Contains(out, c.says) {
			t.Errorf("%s: exit %d, output %q; want exit 2 saying %q", c.name, code, out, c.says)
		}
	}
}
