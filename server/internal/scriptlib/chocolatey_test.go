package scriptlib

import (
	"regexp"
	"strings"
	"testing"
)

// Install Chocolatey (found missing on a Windows 11 computer: the software job said "Chocolatey is not
// installed", and the library could not install it) is in the library once, holds to ADR-0094's form, and is the
// only script that makes web requests outside Network.
func TestInstallChocolatey(t *testing.T) {
	var found *Script
	web := regexp.MustCompile(`(?i)Invoke-WebRequest|Net\.WebClient|Invoke-RestMethod`)
	for _, s := range Scripts() {
		if s.Key == chocolateyInstall {
			c := s
			found = &c
			continue
		}
		if s.Platform == Windows && !strings.HasPrefix(s.Key, "win.network.") && web.MatchString(s.Body) {
			t.Errorf("%s makes web requests outside Network", s.Key)
		}
	}
	if found == nil {
		t.Fatal("the library has no Install Chocolatey")
	}
	if found.Name != "Install Chocolatey" || found.Category != "Software" || !found.DryRun || found.Effect != "change" {
		t.Fatalf("the entry: %+v", found)
	}
	for _, want := range []string{
		"SecurityProtocolType]::Tls12",                   // TLS 1.2
		"https://community.chocolatey.org/install.ps1",   // the official method, a fixed address
		"Test-Path -LiteralPath $choco -PathType Leaf",   // idempotent
		"already installed; nothing was changed",         // check only where it is there
		"$PSCmdlet.ShouldProcess('Chocolatey'",           // the dry run
		"Result: nothing was changed (dry run)",          // says so
		"-Method Head",                                   // a dry run checks the address answers
		"icacls.exe $work /inheritance:r",                // the downloaded script is private until it runs
		"Remove-Item -LiteralPath $work -Recurse -Force", // and removed
	} {
		if !strings.Contains(found.Body, want) {
			t.Errorf("the script lacks %q", want)
		}
	}
	// No Invoke-Expression, no iex, no encoded command, whatever the exception.
	if regexp.MustCompile(`(?i)Invoke-Expression|\biex\b|DownloadString|-EncodedCommand`).MatchString(found.Body) {
		t.Error("the script runs text as code")
	}
}

// The exception is for that one key: the same text under another key is refused.
func TestWebRequestExceptionIsOnlyForInstallChocolatey(t *testing.T) {
	body := strings.Replace(goodPS, `Write-Output "$Name $Days"`, "Invoke-WebRequest https://example.com/x -OutFile x", 1)
	for key, wantErr := range map[string]bool{"win.software.other": true, "win.disk.thing": true, chocolateyInstall: false} {
		fsys := lib(strings.Replace(entry(twoArgs), "win.test.thing", key, 1), "thing.ps1", body)
		_, err := load(fsys, "library")
		if wantErr != (err != nil && strings.Contains(err.Error(), "web requests")) {
			t.Errorf("%s: error %v, want refusal %v", key, err, wantErr)
		}
	}
}
