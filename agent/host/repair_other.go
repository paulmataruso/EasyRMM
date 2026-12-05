//go:build !windows

package host

import (
	"errors"
	"io/fs"
	"os"
	"syscall"
)

// UsrLocalBin is the folder an older agent made root-only (ADR-0084).
const UsrLocalBin = "/usr/local/bin"

// RepairSharedFolder sets dir to 0755 when it is owned by root with mode
// exactly 0700, which is what builds before this fix left /usr/local/bin at.
// It runs once: marker is a file written after the first check, whatever it
// found, so a mode an administrator sets later is left alone.
func RepairSharedFolder(dir, marker string) (repaired bool, err error) {
	if _, err := os.Lstat(marker); err == nil {
		return false, nil
	} else if !errors.Is(err, fs.ErrNotExist) {
		return false, err
	}
	st, err := os.Stat(dir)
	if err == nil && st.IsDir() && st.Mode().Perm() == 0o700 && st.Mode()&(fs.ModeSetuid|fs.ModeSetgid|fs.ModeSticky) == 0 {
		if sys, ok := st.Sys().(*syscall.Stat_t); ok && sys.Uid == 0 {
			if err := os.Chmod(dir, 0o755); err != nil { //nolint:gosec // a shared program folder, as every distribution makes it
				return false, err
			}
			repaired = true
		}
	}
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return false, err
	}
	return repaired, os.WriteFile(marker, []byte("checked\n"), 0o600)
}
