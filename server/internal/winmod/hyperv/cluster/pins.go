package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "6849adb51f8b831769163c4bd0fb101a02f92a58a8ca9a20b8ebdb5c8803fb5e",
	"cluster_status":          "e2277bb93adfc3c00355da54b9d9fd8d779f2554f8794284daff00cc589f204a",
	"cluster_vm_move":         "e84c4d20c99af2c88df75cc904dceece5913b5f0a7761b2799c00467005f22af",
	"cluster_vm_move_storage": "31b1dd4ca513124dbb378c39ed7c8fbd785bdeebc8dff490736a28270b3751ee",
	"cluster_vm_receive":      "69ec0cc92480be8f86851d05203a16c65b641983b6fd37155b3c9045f0effd2a",
}
