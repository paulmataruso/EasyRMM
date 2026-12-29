package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "947a544247b0b662891f44809ece25e70d7fe60c21a349d1056ed2a52c5a4747",
	"cluster_status":          "1ecf10e5b243038f16e7e836c2cbe7b98a51c649a5ee26a2c1442a23f7b404e4",
	"cluster_vm_move":         "84438f6cc2243f63c68fb9eb5ac27fefd161da9fa7db919dd33f46df298202c0",
	"cluster_vm_move_storage": "809d09ae8c63bb0f5462ce3b5dd4037d87656dec9b9cc8f308226bc042c92799",
	"cluster_vm_receive":      "e4c07dd5678dc607fd5ef659e70f5c977341cdca17da836018f094dfa7589a94",
}
