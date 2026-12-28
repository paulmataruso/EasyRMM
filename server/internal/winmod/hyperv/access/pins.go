package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "7eabfb221adfda6dd747a66cb38d29965cd9d48feb9fdf98b1114686bf56b359",
}
