//go:build !windows

package logcollect

import (
	"net"
	"os"
	"strings"
	"syscall"
	"testing"
)

// passFiles sends files over a socket pair as the agent does and returns the
// descriptors the collector receives.
func passFiles(fs []*os.File) ([]*os.File, error) {
	pair, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		return nil, err
	}
	a, b := os.NewFile(uintptr(pair[0]), "a"), os.NewFile(uintptr(pair[1]), "b")
	defer a.Close()
	defer b.Close()
	ca, err := net.FileConn(a)
	if err != nil {
		return nil, err
	}
	defer ca.Close()
	cb, err := net.FileConn(b)
	if err != nil {
		return nil, err
	}
	defer cb.Close()
	if err := SendFiles(ca.(*net.UnixConn), fs); err != nil {
		return nil, err
	}
	for _, f := range fs {
		_ = f.Close()
	}
	return ReceiveFiles(cb.(*net.UnixConn))
}

// A collector that is handed its files as descriptors (Linux, where the logs
// are root's) must still find a copytruncate's rotated copy: the descriptors
// carry their names. E is read, F written, the file copied and truncated, G
// written: every line is emitted once, whatever the copy is named.
func TestCopytruncateOverPassedDescriptorsEmitsEveryLineOnce(t *testing.T) {
	for _, suffix := range []string{"-20261214", ".0", ".old"} {
		t.Run(suffix, func(t *testing.T) {
			c := newCopytruncateFixture(t)
			c.a.Files = func() ([]*os.File, error) {
				var fs []*os.File
				for _, p := range AppFilePaths([]string{c.path}, 5) {
					f, err := os.Open(p)
					if err != nil {
						return nil, err
					}
					fs = append(fs, f)
				}
				return passFiles(fs)
			}
			c.append(0, 2) // E
			var all []string
			got, cur := c.read("", 1000)
			all = append(all, got...)
			c.append(3, 7) // F
			c.copyAndTruncate(c.path + suffix)
			c.append(8, 10) // G
			for range 6 {
				got, cur = c.read(cur, 1000)
				all = append(all, got...)
			}
			if strings.Join(all, "") != numbers(0, 10) {
				t.Fatalf("lines %v", all)
			}
		})
	}
}
