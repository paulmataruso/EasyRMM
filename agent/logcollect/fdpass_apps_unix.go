//go:build !windows

package logcollect

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"strings"
	"time"
)

// ServeApps listens on a Unix socket at path and passes, to each collector that
// asks, the log files of one application of the catalog. The collector sends a
// source name and a newline; the agent (root) opens only the files the catalog
// names for that source, never a path the collector gives.
func ServeApps(ctx context.Context, path string) error {
	_ = os.Remove(path)
	l, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return err
	}
	defer l.Close()
	if err := os.Chmod(path, 0o666); err != nil { //nolint:gosec // as the audit socket: the spool's directory admits only the collector and root
		return err
	}
	go func() { <-ctx.Done(); _ = l.Close() }()
	for {
		c, err := l.AcceptUnix()
		if err != nil {
			if ctx.Err() == nil {
				return err
			}
			return nil
		}
		serveApp(c)
	}
}

func serveApp(c *net.UnixConn) {
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(5 * time.Second))
	buf := make([]byte, 96)
	n, err := c.Read(buf)
	if err != nil || n == 0 {
		return
	}
	source := strings.TrimSpace(string(buf[:n]))
	fs, err := AppFileSet(source)
	if err != nil {
		return
	}
	_ = SendFiles(c, fs)
	for _, f := range fs {
		_ = f.Close()
	}
}

// FetchApp asks the agent's socket for the files of an application and returns
// the descriptors it passes. The caller closes them.
func FetchApp(path, source string) ([]*os.File, error) {
	c, err := net.DialUnix("unix", nil, &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return nil, fmt.Errorf("the agent's application socket: %w", err)
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := c.Write([]byte(source + "\n")); err != nil {
		return nil, err
	}
	fs, err := ReceiveFiles(c)
	if err == nil && len(fs) == 0 {
		return nil, errors.New("the agent passed no files")
	}
	return fs, err
}
