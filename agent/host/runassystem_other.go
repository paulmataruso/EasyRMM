//go:build !windows

package host

import (
	"context"
	"errors"
)

// RunAsSystem is Windows only.
func RunAsSystem(context.Context, string, ...string) error {
	return errors.New("running as SYSTEM through a scheduled task is Windows only")
}
