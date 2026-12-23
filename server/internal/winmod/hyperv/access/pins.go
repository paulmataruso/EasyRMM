package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "825001ab387abc838db1b792f64081469d73678d3c112862b4c9ecfbbc048d98",
}
