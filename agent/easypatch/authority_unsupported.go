//go:build !linux && !windows

package easypatch

// defaultBootstrapCA: there is no patching agent on this platform.
func defaultBootstrapCA() BootstrapCA { return nil }
