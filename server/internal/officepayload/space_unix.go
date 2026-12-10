//go:build unix

package officepayload

import "syscall"

// freeSpace is what an unprivileged process may still write in dir's
// filesystem; ok is false when it cannot be read.
func freeSpace(dir string) (free int64, ok bool) {
	var st syscall.Statfs_t
	if err := syscall.Statfs(dir, &st); err != nil {
		return 0, false
	}
	return int64(st.Bavail) * int64(st.Bsize), true //nolint:gosec // block counts of a real filesystem fit
}
