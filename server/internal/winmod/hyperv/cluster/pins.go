package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "ee90809896bc33b92c3efdaaa0ac176ac05d57edbeca2518912442c3f095e62f",
	"cluster_status":          "6fccf3aea9eb1a865885f86977621b6a039978a671bd7b9137255937a8996245",
	"cluster_vm_move":         "541065cb15f1601341b1b718b2ea0293afc7a8ddbed5dd22a8a54cb5e6a14fd6",
	"cluster_vm_move_storage": "b0213c3ba356be01fdc2dd050774c36bd2fd16f4a359cc04ecdbe8c45cfde5ce",
	"cluster_vm_receive":      "e05adb514371cd8aa662a2156dc69a0fd6b0ab46c4de4628334446df30438701",
}
