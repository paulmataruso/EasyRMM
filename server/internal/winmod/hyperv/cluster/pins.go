package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "74076d977352de0bc9d2c5aafb31dd9eeee067b295ce4376f378f2f5b7ce4657",
	"cluster_status":          "dfb5b973ec8d058d506f25b03bb9dbbaef4ec819c615705148a34c4ca10a9455",
	"cluster_vm_move":         "af37e4029dc12bbdfcf7012c664bd779d4a53047b116b68d98521ceee4501291",
	"cluster_vm_move_storage": "a025c8943b4683e5e85e1ade19d3cdd0a3a51ee47e11aa7eba87bc6c06d6510b",
	"cluster_vm_receive":      "9c07ca1381c10fe4b911d640c3a1648cd076fe98a312a9051a7f4aa98969ea95",
}
