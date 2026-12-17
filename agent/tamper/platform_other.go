//go:build !windows

package tamper

// NewPlatform is nil off Windows: tamper protection is Windows only.
func NewPlatform() Platform { return nil }
