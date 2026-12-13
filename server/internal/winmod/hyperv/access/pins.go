package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "148dc25ef745ff3e0ff22a814bd472b31d8d03a22dac476e5abca9d37a4d477c",
}
