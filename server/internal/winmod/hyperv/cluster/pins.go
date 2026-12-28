package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "ea6361790a8dbcea25c945ea051133097c56a1169fca76db7ae50046eb431399",
	"cluster_status":          "e142409dbe7b2ab70d70ac5804cf28c8b1a99b005168051533bfcff802a61b6c",
	"cluster_vm_move":         "2116152fac87332abc5b2ab2d28efafd47011c4fc0e28dd8f9ffdb2fb0a10b4e",
	"cluster_vm_move_storage": "fcb0e7f9b72e5b8cab938d6e7eb921dd50ad4e90b69e9626b410b5d10868e704",
	"cluster_vm_receive":      "c3f00bbe52e7075089137498c9dafa99d2d76bd80a72c0cb288deecd0e7b64e6",
}
