package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "e9deea1518806cbaaa7e49d223ad2a7beddd4d47bca94e296fe015cea72e4568",
}
