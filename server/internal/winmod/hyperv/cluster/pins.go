package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "a206becb1f5de5acf4991cb4889a318d19f35278458266940c378733116ba099",
	"cluster_status":          "90f4d649896b52568a3c103b0cc4d16fe0f4274e046a5defee45a8bc649dbddf",
	"cluster_vm_move":         "834e76b7c2867df3a4a146a9f75c081223ff5cacf3f55a47bf89df3982074028",
	"cluster_vm_move_storage": "1d149ebf2fa18be95c2c92a2d7e308f7fdf8fb5150e66a90be36d4baf3f95de9",
	"cluster_vm_receive":      "e7ffc51d79e530e56a6717ff3c0fb86d12d9e11de059360a643deed426fdb7d9",
}
