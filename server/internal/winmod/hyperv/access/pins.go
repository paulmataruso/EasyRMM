package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "39a94c82b5137c06b08ab9116b3cec2a030377bfe27d9b369de8566b5c426464",
}
