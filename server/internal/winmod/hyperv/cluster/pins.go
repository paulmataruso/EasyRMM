package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_status": "b811ca6d336fb541799a2ee950e0ef8317649751935675d07e8e2f90712fb225",
}
