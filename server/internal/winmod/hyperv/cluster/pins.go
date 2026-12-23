package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_status": "af2cc26abb62362548032a4e5ca435b6083bbf61f5547c6cf71b86cdee97b30e",
}
