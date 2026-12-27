package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "69eb6b4035cf1ba88f75205e62057bda75fbe9f463545c50e0cf807cf563f7cd",
	"cluster_status":          "7474c32af03310f78cc281a33670533c83850e8a03b8c5d2c3504168c49b4149",
	"cluster_vm_move":         "5001c0ce6d1d4572f01cbbda037976324916bacc1978eefd8d20d0997f553fe9",
	"cluster_vm_move_storage": "8c2cc0a9d38ae81b94e3f72c5528cbaa45cdeeed711bfdd85bba8d5344834c7b",
	"cluster_vm_receive":      "ffa96673bacf2a070357597d2f6dba90c65433dfaab6f379ee65efdd66a1ea4e",
}
