//go:build windows

package jobs

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// TestOfficeODTUploadOnWindows runs Get-OdtSetup the way a computer does when the operator
// uploaded the Office Deployment Tool (WP-O6), with Microsoft's download made to fail. The
// upload is checked by Authenticode like the download, before anything in it runs: an unsigned
// file, a file signed by Microsoft Windows and a signed file with a changed byte are all
// refused, both as the fallback and as the chosen tool, and the chosen tool never tries the
// download.
func TestOfficeODTUploadOnWindows(t *testing.T) {
	dir := t.TempDir()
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
	files := map[string]string{"unsigned": unsigned, "windows": notepad}
	if signed := filepath.Join(os.Getenv("ProgramFiles"), `PowerShell\7\pwsh.exe`); fileExists(signed) {
		b, err := os.ReadFile(signed)
		if err != nil {
			t.Fatal(err)
		}
		b[0x600] ^= 0xFF
		tampered := filepath.Join(dir, "tampered.exe")
		if err := os.WriteFile(tampered, b, 0o600); err != nil {
			t.Fatal(err)
		}
		files["tampered"] = tampered
	}

	// Run is one case: the upload's file as the inputs folder holds it, the source the request
	// names, and everything Get-OdtSetup said or threw, with whether it tried the download.
	var sb strings.Builder
	sb.WriteString(`function Save-OdtDownload([string]$Url, [string]$Path) { $script:Tried = $true; return 'download: blocked' }
function Run([string]$Name, [string]$File, [string]$Source) {
  $script:Tried = $false
  $in = Join-Path $env:TEMP ('odt-in-' + [guid]::NewGuid().ToString('N'))
  $work = Join-Path $env:TEMP ('odt-work-' + [guid]::NewGuid().ToString('N'))
  $null = New-Item -ItemType Directory -Path $in, $work
  $env:EASYRMM_JOB_INPUTS = $null
  if ($File) { Copy-Item -LiteralPath $File -Destination (Join-Path $in 'odt-abc123.exe'); $env:EASYRMM_JOB_INPUTS = $in }
  $out = & { try { Get-OdtSetup $work $Source 6>&1 } catch { 'THROW ' + $_.Exception.Message } } | Out-String
  Case $Name (($out -replace '\s+', ' ').Trim() + ' |tried=' + $script:Tried)
  $env:EASYRMM_JOB_INPUTS = $null
  Remove-Item -LiteralPath $in, $work -Recurse -Force
}
Run 'nofile-auto' '' ''
Run 'nofile-uploaded' '' 'uploaded'
`)
	for name, f := range files {
		sb.WriteString("Run " + psq(name+"-auto") + " " + psq(f) + " ''\n")
		sb.WriteString("Run " + psq(name+"-uploaded") + " " + psq(f) + " 'uploaded'\n")
	}
	got := officePwsh(t, windowsPowerShell(), sb.String())

	if g := got["nofile-auto"]; !strings.Contains(g, "THROW Could not get the Office Deployment Tool (download: blocked).") || !strings.HasSuffix(g, "|tried=True") {
		t.Errorf("without an upload the download's failure is the answer: %q", g)
	}
	if g := got["nofile-uploaded"]; !strings.Contains(g, "THROW The uploaded Office Deployment Tool was chosen, but this computer did not receive it.") || !strings.HasSuffix(g, "|tried=False") {
		t.Errorf("choosing the upload without one fails before any download: %q", g)
	}
	for name := range files {
		g := got[name+"-auto"]
		if !strings.Contains(g, "Microsoft's download did not work: Could not get the Office Deployment Tool (download: blocked). Using the uploaded Office Deployment Tool.") ||
			!strings.Contains(g, "THROW The Office Deployment Tool (odt-uploaded) was not trusted (signature:") ||
			!strings.Contains(g, "nothing was run") || !strings.HasSuffix(g, "|tried=True") {
			t.Errorf("%s as the fallback: %q", name, g)
		}
		g = got[name+"-uploaded"]
		if strings.Contains(g, "Microsoft's download did not work") ||
			!strings.Contains(g, "THROW The Office Deployment Tool (odt-uploaded) was not trusted (signature:") || !strings.HasSuffix(g, "|tried=False") {
			t.Errorf("%s as the chosen tool: %q", name, g)
		}
	}
	if g := got["unsigned-auto"]; !strings.Contains(g, "signature: NotSigned") {
		t.Errorf("an unsigned upload must be NotSigned: %q", g)
	}
}

func fileExists(p string) bool {
	_, err := os.Stat(p)
	return err == nil
}
