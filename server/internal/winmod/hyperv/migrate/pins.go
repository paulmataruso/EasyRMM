package migrate

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_migrate":         "90b6374e75f10d884ca34be36b76281fb07c34be48d247d089777f4d2752fd17",
	"vm_migrate_check":   "7c3e9f94648ac8bd7d86ea2d32c7ef8daf44ecda6000afe002abafb63bff6f12",
	"vm_migrate_receive": "105e480debb07a7edf37706c0e1a785125226f65b64af993bc3c67ab7a9dcf67",
}
