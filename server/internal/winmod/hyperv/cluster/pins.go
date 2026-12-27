package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "d9f1c1641353440490b73e5c65ff8eca3e8e822215bfd3ad7b949097c612b79c",
	"cluster_status":          "829c6a8c1d47c4e51d4651f2462c8a84489fa9c5e918abc45462526e31ec01e9",
	"cluster_vm_move":         "3d98ed803b92827d3bd98f327bbefbef6c90236256725e42e7274f4a52d51cb6",
	"cluster_vm_move_storage": "fcd4e39967a864b08592c8040667d05f0422ed100c306697037e03aa0ad50c2e",
	"cluster_vm_receive":      "e83a43d4546d60dabe680615a6c84d7d9930b4e5efeadfbafb40984d1e97ded0",
}
