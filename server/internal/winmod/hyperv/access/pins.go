package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "d12bdfbfdef5d9e10c694323bf850c53d53f668606a8fc68ef5b87d3a1f4d896",
}
