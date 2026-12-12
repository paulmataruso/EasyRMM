package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "9133c2aab3aab51a065e2f5698fec0398aa3670f20f9db506d991d9969bb54fb",
}
