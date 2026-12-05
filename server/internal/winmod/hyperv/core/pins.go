package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "9e68b89fe2abc8541ebe0bd0116620423c3569ed9e7074922b6f67f4e04690fc",
	"inventory":     "cafbe8b4497478a40ec35928469ef1c8249ffb187ff92f3f3052671ded8f9dcf",
	"status":        "fbb9a1726aed1e793127bb79751646244ee912a6915d5638bbbc2c8f98223bff",
	"tasks":         "8a3a1fa2c267618df216866857b9ff01f0c0760d7a1ad292668835cb60710cba",
	"tools_install": "83c4a07e74c1564273f4d716296ce5328cd297296e3ed4a2f874e56020e7616f",
	"vm_get":        "87a49bf953ca0404c3bee6ee1e317d9edb252c75323f8b5ad33a4e22062b0c12",
	"vm_list":       "adf3217ac7b8e0be90a4be841cc23bbd9a5e320aa12896ff355599d2545b115f",
}
