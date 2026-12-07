//go:build !windows

package state

// sharingViolation is a Windows error; elsewhere a file in use does not stop a rename.
func sharingViolation(error) bool { return false }
