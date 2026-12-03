//go:build unix

package logstore

import "syscall"

// statfs reads a filesystem's size and the space available to an unprivileged
// process (the server's, not root's reserved blocks).
func statfs(dir string) (Space, error) {
	var st syscall.Statfs_t
	if err := syscall.Statfs(dir, &st); err != nil {
		return Space{}, err
	}
	bs := uint64(st.Bsize) //nolint:gosec // a filesystem's block size is positive
	return Space{Total: st.Blocks * bs, Free: st.Bavail * bs}, nil
}
