package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "fd46e9f11294692c307656da799b865aed69b23c3c219b0f6df448c999f121d0",
}
