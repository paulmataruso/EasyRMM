package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "b4ef4ff44ec9984e59de855d9b5ed14c765648ae90a665ebd5944ba85777b76a",
}
