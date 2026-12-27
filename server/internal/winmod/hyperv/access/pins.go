package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "797cdda0da14965e13470b9ec4973c85b3b64dd871a5ff26d241a6b37e983db3",
}
