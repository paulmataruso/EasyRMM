//go:build !windows

package registry

// defaultOptions are the options of a run: where there is no Windows there is
// no ownership reader and no hardening manifest.
func defaultOptions(version string) Options { return Options{AgentVersion: version} }
