//go:build windows

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func schtasks(args ...string) error {
	return exec.Command(filepath.Join(os.Getenv("SystemRoot"), `System32\schtasks.exe`), args...).Run() //nolint:gosec // fixed system binary
}

func watchRunning(marker string) bool {
	out, err := exec.Command("powershell.exe", "-NoProfile", "-Command", //nolint:gosec // fixed binary, test only
		`@(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*`+marker+`*' -and $_.ProcessId -ne $PID }).Count`).Output()
	return err == nil && strings.TrimSpace(string(out)) != "0"
}

// The uninstall rule removes a change's task and also ends its running watch: deleting a task does not end its process. The same
// Remove runs for the agent's own removal (removeHostRun), so this covers both.
func TestRemoveEndsARunningWatch(t *testing.T) {
	const marker = "Start-Sleep -Seconds 297"
	name := `EasyRMM change revert 0000cafe`
	if err := schtasks("/Create", "/TN", name, "/SC", "ONCE", "/ST", "00:00", "/RU", "SYSTEM", "/RL", "HIGHEST", "/F",
		"/TR", `powershell.exe -NoProfile -Command `+marker); err != nil {
		t.Skipf("a task cannot be made here (not an administrator?): %v", err)
	}
	defer func() { _ = schtasks("/End", "/TN", name); _ = schtasks("/Delete", "/TN", name, "/F") }()
	if err := schtasks("/Run", "/TN", name); err != nil {
		t.Fatal(err)
	}
	up := false
	for i := 0; i < 40 && !up; i++ {
		time.Sleep(500 * time.Millisecond)
		up = watchRunning("297")
	}
	if !up {
		t.Fatal("the stand-in watch never started")
	}
	if err := (windowsHostRun{root: "Change", taskPrefix: "EasyRMM change revert "}).Remove(); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 20; i++ {
		if !watchRunning("297") {
			return
		}
		time.Sleep(500 * time.Millisecond)
	}
	t.Error("the watch is still running after Remove")
}
