package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "38cf6c000e215b44392eaa5194030d57c28d903556f07fc9678ce13bd47b35e5",
	"checkpoint_create": "7bfa1baf25e1896f921c5a8cc567a80c9d35e55ca42ad1c4c151226e18d98078",
	"checkpoint_delete": "b093f3541ccf2938c6a95403d3b259d6867fa42e179bfd5ddb6ace610171fc1a",
	"checkpoint_list":   "832da7cb8cb2f59465f477cc64fba7e6fcd93ec185f49abfaacb643a13dfc0c7",
	"checkpoint_rename": "7a6d47f60a0044ce4ce1b6ea6e729b20ac62871766936e7a176a86093d106483",
}
