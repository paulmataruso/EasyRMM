package easypatch

import (
	"context"
	"fmt"
	"os"
	"path/filepath"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

// uninstallKeys are the two places Windows Installer lists installed programs.
var uninstallKeys = []string{
	`SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall`,
	`SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall`,
}

func installedEntries() []uninstallEntry {
	var out []uninstallEntry
	for _, path := range uninstallKeys {
		k, err := registry.OpenKey(registry.LOCAL_MACHINE, path, registry.ENUMERATE_SUB_KEYS)
		if err != nil {
			continue
		}
		names, _ := k.ReadSubKeyNames(-1)
		_ = k.Close()
		for _, n := range names {
			sub, err := registry.OpenKey(registry.LOCAL_MACHINE, path+`\`+n, registry.QUERY_VALUE)
			if err != nil {
				continue
			}
			name, _, _ := sub.GetStringValue("DisplayName")
			_ = sub.Close()
			out = append(out, uninstallEntry{Key: n, DisplayName: name})
		}
	}
	return out
}

// Remove uninstalls the EasyPatch agent's package with Windows Installer, then takes away what is left of its service and its folder
// when the package was not listed (a cut-short update leaves that). It never touches anything but the EasyPatch agent's own names.
func (windowsSystem) Remove(ctx context.Context) error {
	sys, err := windows.GetSystemDirectory()
	if err != nil {
		return fmt.Errorf("finding msiexec: %w", err)
	}
	for _, code := range productCodes(installedEntries()) {
		log := filepath.Join(os.TempDir(), "easypatch-uninstall.log")
		if err := msiexec(ctx, sys, log, []string{"/x", code, "/qn", "/norestart", "/l*v", log}); err != nil {
			return err
		}
	}
	scexe := filepath.Join(sys, "sc.exe")
	if code, _, err := run(ctx, "", nil, scexe, "query", WindowsService); err == nil && code == 0 {
		_, _, _ = run(ctx, "", nil, scexe, "stop", WindowsService)
		if _, _, err := run(ctx, "", nil, scexe, "delete", WindowsService); err != nil {
			return err
		}
	}
	if exe := binaryPath(); exe != "" {
		if err := os.RemoveAll(filepath.Dir(exe)); err != nil {
			return fmt.Errorf("removing %s: %w", filepath.Dir(exe), err)
		}
	}
	return nil
}
