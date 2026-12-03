//go:build !windows

package main

// windowsPowerShell is only used on Windows.
func windowsPowerShell() string { return "powershell.exe" }
