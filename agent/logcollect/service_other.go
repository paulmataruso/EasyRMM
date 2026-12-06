//go:build !windows

package logcollect

import (
	"context"
	"errors"
)

// RunService is Windows' service host; elsewhere the collector is a systemd
// unit that runs `collect` as an ordinary process.
func RunService(string, func(context.Context) error) error {
	return errors.New("the collector runs as a Windows service on Windows only")
}
