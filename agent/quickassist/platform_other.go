//go:build !windows

package quickassist

import "os"

// BaseFor is where a session's folder goes: the user's runtime folder, else
// the temp folder.
func BaseFor(bool) string { return DefaultBase() }

// Relaunch is for Windows' UAC; elsewhere the user runs the program as the
// account they want.
func Relaunch(string, []string) bool { return false }

func removeNodeKeys(string) []string { return nil }

// PrepareBase makes the base folder, private to the account that runs.
func PrepareBase(base string) error { return os.MkdirAll(base, 0o700) }
