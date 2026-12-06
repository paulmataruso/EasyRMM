package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "3e6b8ece6eb3d46c15887c46815455c5b15f7387b9ea2b633e1c224a82d5f4ec",
	"vm_pause":    "08624247e6d7e30e6b96adac898f5498c5edbd4e7d5f1573c8de3113f29737a8",
	"vm_reset":    "ccb8a39f6e067e9a3d37724ddcdd017a0e90eb7ae408c0f431033ec443b84397",
	"vm_restart":  "c66b5299ad234dffff6ddb1e47afb212ce30e5589417e45579ed8bf7e8023bd6",
	"vm_resume":   "c781102ab222bfe689b89ec8a758485905b866a1a41a5856de1b6c9cfe2feec9",
	"vm_save":     "9f63c8e06e7ac157f0c6e21bec23ca8067d65cba72ba6b3a02bb30eb981d60b9",
	"vm_shutdown": "fe9f165c20401019bd8f1c4f15ef5b821edb61ffb8053875b0530e714fdc802f",
	"vm_start":    "38443eb8cf2f58c25c4cf9aaece2bd04ecc838ae231969a0a031f93061284884",
	"vm_turn_off": "097378a6c1ae68be0768eb6eebb08ff526f88fc7a564dcee58a3ec6f15ff0c3f",
}
