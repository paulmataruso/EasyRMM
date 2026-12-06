//go:build !windows

package main

// platformHyperVHost: only Windows has the Hyper-V module's runner.
func platformHyperVHost() hyperVHost { return nil }

// platformHostRunHosts: only Windows has the change record and the CA restore.
func platformHostRunHosts() []hyperVHost { return nil }
