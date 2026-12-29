package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "fdd9d7ec3c4448bf0696fa0249c0498b0e617c6edb78d974df63a5b6477c876f",
}
