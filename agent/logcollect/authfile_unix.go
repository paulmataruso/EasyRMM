//go:build !windows

package logcollect

import (
	"errors"
	"os"
)

// authLogs are the authentication log's files: Debian's and Ubuntu's, then
// Red Hat's. Rotated ones come first, the current one last.
var authLogs = [][]string{
	{"/var/log/auth.log.1", "/var/log/auth.log"},
	{"/var/log/secure"},
}

// HaveAuthFile says whether one of the authentication log's files exists.
func HaveAuthFile() bool {
	for _, set := range authLogs {
		for _, p := range set {
			if _, err := os.Stat(p); err == nil {
				return true
			}
		}
	}
	return false
}

// AuthFiles opens the authentication log's files read-only, for the agent to
// pass to the collector; the files are readable by root and adm only. With
// keeps false (the journal keeps messages) it passes none.
func AuthFiles(journalKeepsNothing bool) ([]*os.File, error) {
	if !journalKeepsNothing {
		return nil, nil
	}
	var out []*os.File
	for _, set := range authLogs {
		for _, p := range set {
			if f, err := os.Open(p); err == nil { //nolint:gosec // fixed paths
				out = append(out, f)
			}
		}
		if len(out) > 0 {
			return out, nil
		}
	}
	return nil, errors.New("no authentication log to read")
}
