package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "76a33ecd3f19c0c2d35ec90d86e2b71f862ec95722b362e477a97146ac6992a0",
}
