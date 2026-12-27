package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "a8e1b6e0c127b49727cb5f8036a096f1f5a0805dcf299615164f3467cb45c498",
}
