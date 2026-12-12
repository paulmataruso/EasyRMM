package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "65622341ac2f8a6afbb317d0ea689a1dfd1b23a756e1c7e726241d0b9d3550a2",
}
