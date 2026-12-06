package logcollect

import (
	"os"
	"path/filepath"
)

// LogFile is the collector service's own log, in its spool: a service has no
// console, and the spool is the one folder its account writes. It holds the
// collector's warnings, not events.
const (
	LogFile = "collector.log"
	// logLimit is the size at which the log moves to LogFile+".1", replacing
	// the one before: two files of at most this size are all there is.
	logLimit = 1 << 20
)

// OpenLog opens the collector's log in dir for appending, first moving a log
// over its size aside.
func OpenLog(dir string) (*os.File, error) {
	p := filepath.Join(dir, LogFile)
	if fi, err := os.Stat(p); err == nil && fi.Size() >= logLimit {
		_ = os.Remove(p + ".1")
		if err := os.Rename(p, p+".1"); err != nil {
			return nil, err
		}
	}
	return os.OpenFile(p, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600) //nolint:gosec // the collector's own spool
}
