//go:build !windows

package main

// platformHyperVHost: only Windows has the Hyper-V module's runner.
func platformHyperVHost() hyperVHost { return nil }
