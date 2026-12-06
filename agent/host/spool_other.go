//go:build !windows

package host

import "errors"

// ProtectSpool is Windows' collector spool; elsewhere the collector's unit
// makes its own state directory.
func ProtectSpool(string, string) error {
	return errors.New("the collector's spool is protected by its unit, not by the agent")
}
