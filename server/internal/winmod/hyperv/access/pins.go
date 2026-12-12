package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "23d460e27c45554cba05f6ff07106dc4ef9bb860e64a3ebbeece54e347431249",
}
