package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_status": "4befb3815f107f4c1811d82e4d95c6e56404a69f5c5ba39cace1eab6f2229a0d",
}
