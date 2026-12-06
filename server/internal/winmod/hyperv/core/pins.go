package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "d81a9c497fcb582b936681a3a36e26b80d83db1b9ff95c63c3278f70cab6f34c",
	"inventory":     "f5784d31e62b7dee2a80e9dec1f3043bb01c665d869f2740515ba8c057c4697b",
	"status":        "5f7da8560ff2431c6e716f309ac6afd89c30d2a5d59ada5af408c8ce8847ab8a",
	"tasks":         "8a21986e049c19bab453b90772879ad0b72835f785be42f1708dd3d486d5453f",
	"tools_install": "91ee7817ba3ff47b5c433a05c1d7cb7f594959cd08b3f9201d7b185568a5ee53",
	"vm_get":        "aea876e04c4cbb973337925b6d2e72ac01ac500b87f935ec7e20eaac5ccfa2f1",
	"vm_list":       "4bdb7216f2a54d193642d3ea244aca1849bed44eb822e898c95a48ce361c928f",
}
