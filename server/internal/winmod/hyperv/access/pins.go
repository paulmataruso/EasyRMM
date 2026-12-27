package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "9fe5c75d135de918e1bb1df5938d130980d54296d3ac6443c335e55f6f7f9059",
}
