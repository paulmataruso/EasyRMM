package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "794c0099475b6f2e87d43b56846ca8ad3205ffed31a2fcd3e885e349d5f3410f",
	"inventory":     "e4e0db022831ee6fddd74eba93c5d30bfd358f88ac6c673db485e344d7d40d5f",
	"status":        "2df60d2561d4649555123154ae27235357462a562366f6e5f68c7b291fc465d7",
	"tasks":         "bf50426af2a9906701b2af689abd04bde99f26f616ec589fc26c1066b8caba38",
	"tools_install": "590411c287a5806a15b79d7bd22c975d8bbce2f30c1dc1dfd1e2c03e56b2ca9e",
	"vm_get":        "b9226e6634e835be40931015eb8a117aaa1b38e3695b5e92fa7b6e36f5839261",
	"vm_list":       "2cba7d6700a943ad7322e7f08bc5baed4c1a6e791bd04c36bff73450b465cf48",
}
