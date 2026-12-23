package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "6a5db70ca555c4361316cda641bd804a5a62f160ad814a8ae4cb3a5e35852ba6",
}
