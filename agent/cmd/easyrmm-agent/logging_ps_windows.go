//go:build windows

package main

import "github.com/paulmataruso/easyrmm/agent/powershell"

// windowsPowerShell is Windows PowerShell 5.1, which ADR-0054's reader runs in.
func windowsPowerShell() string { return powershell.DesktopPath() }
