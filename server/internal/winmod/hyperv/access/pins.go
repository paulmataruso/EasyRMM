package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "a9317eb8e000cd9f7ce45f1490f766adda8712b378ac6ccbedb8dcb99d86f653",
}
