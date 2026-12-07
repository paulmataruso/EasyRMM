package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "f66577f4de453abf9492744d3e24e2a83b3520a290162acddd9fb8d16a834273",
}
