package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "ee90809896bc33b92c3efdaaa0ac176ac05d57edbeca2518912442c3f095e62f",
	"cluster_status":          "848590bce150cafa1d131b2070662e3505cf613edc6f2856dfbaa90557552ae4",
	"cluster_vm_move":         "f369ef818b0fe6815ce13c094d2e8ea7aae7476ae51891beaa5d2c0472f4a4b8",
	"cluster_vm_move_storage": "cb8cd546be0a5a897ccc4c259f9f34d80da1be52a95d42f513388f54e2c6a28a",
	"cluster_vm_receive":      "3cc8df1fc2566e1f77623f1e0fd0857b98b3eef1dd83aa5d4f3db3afbc537a85",
}
