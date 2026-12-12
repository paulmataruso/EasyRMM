package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "2aa20e469a9349408b1cec352a2c1fd8ea4375c4e9b3b0254ebcd04bd91ff28e",
}
