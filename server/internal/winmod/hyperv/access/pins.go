package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "cb18d8f837dc5c846bbca2d2f72a48c3aeb0db3c565b0ad2d92e677729767f7b",
}
