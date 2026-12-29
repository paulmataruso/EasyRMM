package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "965f6f5a7436c14789d194765e60f4bbc03df001b47741ddfcb9b41671dece9a",
	"cluster_status":          "f0467a012b6cd55dd176bcaba16eef1cb0908c252cdeabb9a94518bfae471984",
	"cluster_vm_move":         "da4bb806e756c2b3ba42d4dc6cb394d7267e68dbdd2d9e7340239cc20b0906a5",
	"cluster_vm_move_storage": "82195943dbb0c00e9f68abdeea29cb49b3367e45023f146604252d8d63f87224",
	"cluster_vm_receive":      "149b910601bb4a1d3f97e81e4b21928d048aeba7bfc8af511c548961c4163f0f",
}
