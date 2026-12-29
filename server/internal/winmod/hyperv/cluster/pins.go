package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "ee90809896bc33b92c3efdaaa0ac176ac05d57edbeca2518912442c3f095e62f",
	"cluster_status":          "6fccf3aea9eb1a865885f86977621b6a039978a671bd7b9137255937a8996245",
	"cluster_vm_move":         "3c1923d79a36330914cb07df0adbd058707ba6e46adc696c686462689ee082a6",
	"cluster_vm_move_storage": "b0213c3ba356be01fdc2dd050774c36bd2fd16f4a359cc04ecdbe8c45cfde5ce",
	"cluster_vm_receive":      "eca4698ad877da084796491f7238abcc56bb87af9f77be5964ee10c1610bdc9d",
}
