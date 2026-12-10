package inventory

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// winbox builds a Windows-like set of folders in a temp directory.
type winbox struct {
	t  *testing.T
	f  managerFolders
	pd string
}

func newWinbox(t *testing.T) *winbox {
	t.Helper()
	root := t.TempDir()
	m := &winbox{t: t, f: managerFolders{ProgramData: filepath.Join(root, "ProgramData"), ProgramFiles: filepath.Join(root, "Program Files")}}
	m.mkdir(m.f.ProgramData, "EasyRMM")
	m.mkdir(m.f.ProgramFiles, "WindowsApps")
	return m
}

func (m *winbox) mkdir(parts ...string) string {
	m.t.Helper()
	p := filepath.Join(parts...)
	if err := os.MkdirAll(p, 0o755); err != nil {
		m.t.Fatal(err)
	}
	return p
}

func (m *winbox) file(content string, parts ...string) {
	m.t.Helper()
	p := filepath.Join(parts...)
	m.mkdir(filepath.Dir(p))
	if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
		m.t.Fatal(err)
	}
}

func (m *winbox) winget(folder string) {
	m.file("x", m.f.ProgramFiles, "WindowsApps", folder, "winget.exe")
}

func (m *winbox) choco() { m.file("x", m.f.ProgramData, "chocolatey", "bin", "choco.exe") }

func (m *winbox) report(json string) {
	m.file(json, m.f.ProgramData, "EasyRMM", managerReportName)
}

const goodReport = `{"checkedAt":"2026-12-10T04:00:00Z","winget":{"ok":true,"version":"1.30.320","reason":""},"choco":{"ok":true,"version":"2.7.5","reason":""}}`

func TestPackageManagersAllWork(t *testing.T) {
	m := newWinbox(t)
	m.winget("Microsoft.DesktopAppInstaller_1.30.320.0_x64__8wekyb3d8bbwe")
	m.choco()
	m.report(goodReport)
	got := readPackageManagers(m.f)
	if !got.Winget.OK || !got.Winget.Present || got.Winget.Version != "1.30.320" || !got.Choco.OK || got.Choco.Version != "2.7.5" || got.CheckedAt != "2026-12-10T04:00:00Z" {
		t.Fatalf("%+v", got)
	}
	if got.Winget.Reason != "" || got.Choco.Reason != "" {
		t.Fatalf("a manager that works has a reason: %+v", got)
	}
}

// What is on the computer now beats what the step said: a program that was
// removed is never OK, whatever the report says.
func TestPackageManagersGoneBeatsTheReport(t *testing.T) {
	m := newWinbox(t)
	m.choco() // winget is not there
	m.report(goodReport)
	got := readPackageManagers(m.f)
	if got.Winget.Present || got.Winget.OK || got.Winget.Reason != "Not installed." || got.Winget.Version != "" {
		t.Fatalf("winget: %+v", got.Winget)
	}
	if !got.Choco.OK {
		t.Fatalf("choco: %+v", got.Choco)
	}
}

func TestPackageManagersNotCheckedYetAndFailed(t *testing.T) {
	m := newWinbox(t)
	m.winget("Microsoft.DesktopAppInstaller_1.30.320.0_x64__8wekyb3d8bbwe")
	m.choco()
	// No report: both are there and not verified, which is not OK.
	got := readPackageManagers(m.f)
	if got.Winget.OK || !got.Winget.Present || got.Winget.Reason != "Installed, not checked yet." || got.CheckedAt != "" {
		t.Fatalf("no report: %+v", got)
	}
	// The step says why one does not work.
	m.report(`{"checkedAt":"2026-12-10T04:00:00Z","winget":{"ok":false,"version":"1.9","reason":"winget starts but cannot list its sources: x"},"choco":{"ok":true,"version":"2.7.5"}}`)
	got = readPackageManagers(m.f)
	if got.Winget.OK || got.Winget.Reason != "winget starts but cannot list its sources: x" || got.Winget.Version != "1.9" || !got.Choco.OK {
		t.Fatalf("failed: %+v", got)
	}
	// Absent, with the step's reason (no internet).
	m = newWinbox(t)
	m.report(`{"checkedAt":"2026-12-10T04:00:00Z","winget":{"ok":false,"reason":"Could not download winget: no internet access from this computer."},"choco":{"ok":false,"reason":"Not installed."}}`)
	got = readPackageManagers(m.f)
	if got.Winget.Present || !strings.HasPrefix(got.Winget.Reason, "Could not download winget") || got.Choco.Reason != "Not installed." {
		t.Fatalf("absent: %+v", got)
	}
	// A report that says OK for a program that is not there is not believed.
	m = newWinbox(t)
	m.report(goodReport)
	got = readPackageManagers(m.f)
	if got.Winget.OK || got.Choco.OK || got.Winget.Reason != "Not installed." {
		t.Fatalf("a report was believed over the computer: %+v", got)
	}
}

func TestPackageManagersHostileReport(t *testing.T) {
	m := newWinbox(t)
	m.choco()
	// Not JSON, too big, wrong shapes, control characters, a long reason, a bad time.
	for name, rep := range map[string]string{
		"not json":  `not json`,
		"too big":   `{"choco":{"reason":"` + strings.Repeat("x", 9000) + `"}}`,
		"wrong typ": `{"winget":"ok","choco":5}`,
		"empty":     ``,
	} {
		m.report(rep)
		got := readPackageManagers(m.f)
		if got.Choco.OK || got.Choco.Reason != "Installed, not checked yet." {
			t.Fatalf("%s: %+v", name, got.Choco)
		}
	}
	m.report(`{"checkedAt":"yesterday","choco":{"ok":false,"reason":"` + strings.Repeat("y\\u0000é\\n", 300) + `"}}`)
	got := readPackageManagers(m.f)
	if got.CheckedAt != "" || len(got.Choco.Reason) > 200 || strings.ContainsAny(got.Choco.Reason, "\x00\n") {
		t.Fatalf("%q %q", got.CheckedAt, got.Choco.Reason)
	}
}

// The newest App Installer is the one that counts; folders without a
// winget.exe (the resources package, a leftover) and other packages are not.
func TestWingetProgramChoosesTheNewest(t *testing.T) {
	m := newWinbox(t)
	m.winget("Microsoft.DesktopAppInstaller_1.9.25180.0_x64__8wekyb3d8bbwe")
	m.winget("Microsoft.DesktopAppInstaller_1.30.320.0_x64__8wekyb3d8bbwe")
	m.winget("Microsoft.DesktopAppInstaller_1.4.0.0_x64__8wekyb3d8bbwe")
	m.mkdir(m.f.ProgramFiles, "WindowsApps", "Microsoft.DesktopAppInstaller_2026.1205.334.0_neutral_~_8wekyb3d8bbwe")
	m.file("x", m.f.ProgramFiles, "WindowsApps", "Other.App_99.0.0.0_x64__8wekyb3d8bbwe", "winget.exe")
	m.file("x", m.f.ProgramFiles, "WindowsApps", "Microsoft.DesktopAppInstaller_1.99.0.0_x64__evil", "winget.exe")
	got := wingetProgram(m.f.ProgramFiles)
	if !strings.Contains(got, "1.30.320.0") {
		t.Fatalf("chose %s", got)
	}
	if wingetProgram(filepath.Join(t.TempDir(), "none")) != "" {
		t.Fatal("a folder that is not there has a winget")
	}
}

func TestChocoProgramFolders(t *testing.T) {
	m := newWinbox(t)
	if chocoProgram(m.f) != "" {
		t.Fatal("found Chocolatey on a winbox without it")
	}
	m.f.ChocolateyInstall = filepath.Join(filepath.Dir(m.f.ProgramData), "choco-elsewhere")
	m.file("x", m.f.ChocolateyInstall, "bin", "choco.exe")
	if got := chocoProgram(m.f); !strings.Contains(got, "choco-elsewhere") {
		t.Fatalf("ChocolateyInstall was not used: %s", got)
	}
}
