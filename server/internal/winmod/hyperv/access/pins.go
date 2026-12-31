package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "01b8d8c8e7e56a43a7caf1c8fcab8600d94da27401b11045e2f41f9f5dd04a4b",
}
