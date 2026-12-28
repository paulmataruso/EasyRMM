package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "d6b18aa45504aa0530a721b71dff92a004f6fa5af3bcb39111a01bdd8be31c9a",
	"cluster_status":          "9d9301adb040e9ff2e26250e76b843333ce815b09774ad5d821c7af3ff60241c",
	"cluster_vm_move":         "d27bd94278dc02829c580af4e8374c547c2da859a2b38874e86f4dff17a5e2ab",
	"cluster_vm_move_storage": "6f68694d399d6405666fdd8e7a3e38f49863524b1cfd32343b59c1fb8e87742c",
	"cluster_vm_receive":      "10500011795386c7b40fb720599e8cbeeebb2ce1215e363e092542bf994463fd",
}
