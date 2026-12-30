package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "ee90809896bc33b92c3efdaaa0ac176ac05d57edbeca2518912442c3f095e62f",
	"cluster_status":          "6fccf3aea9eb1a865885f86977621b6a039978a671bd7b9137255937a8996245",
	"cluster_vm_move":         "f369ef818b0fe6815ce13c094d2e8ea7aae7476ae51891beaa5d2c0472f4a4b8",
	"cluster_vm_move_storage": "aa4fbf1b1d4dc8e3bfd7ae6230d7204e62d8af485d101f659fa8ecc029b73dc1",
	"cluster_vm_receive":      "3cc8df1fc2566e1f77623f1e0fd0857b98b3eef1dd83aa5d4f3db3afbc537a85",
}
