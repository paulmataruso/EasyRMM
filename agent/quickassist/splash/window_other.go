//go:build !windows

package splash

import "errors"

// ErrNoWindow is returned where there is no splash window: the runner there
// keeps its terminal behaviour (ADR-0080, amended 2026-12-12).
var ErrNoWindow = errors.New("this platform has no splash window")

// Start has no window to open.
func Start(*Machine) error { return ErrNoWindow }
