package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "7fb8016bffc11d406f45d425897a1c6aaf2f437ef14187a17a0354070d6f7fed",
}
