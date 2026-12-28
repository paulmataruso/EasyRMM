package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "bd71146714874c878f2d8c5b5f24c2c9e479504b31fd09a14c38bc531074a38d",
	"checkpoint_create": "bcb9ceb528d21c25cd2515e161ba5286083aeadfc4cb157c370d609cc06dcabe",
	"checkpoint_delete": "3f1155c9c5cef1edb13d19990fc031117956380d0dd2345b53ac00f6264a68f6",
	"checkpoint_list":   "4b58229d8425de463c8dfd25802ea04abed633e06dc0f5d5bc8db7e2d71de087",
	"checkpoint_rename": "4941f716168839f446794bb2d99f2fb6e385d08a359295c05a63561eec085de2",
}
