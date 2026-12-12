package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export": "4ab445ddb300b10f05d4fb8ab64c811eaa5c1ac1df3851eadcb201873a352171",
	"import_check":      "e88751fa44010a2ef0418779551aa6ebae1e1290323f8d8b5717b620d1789212",
	"vm_export":         "2f46d617305cbf67d33d5a59ddc6b1a2021fd85da56abc074e8c0d267a9a3d17",
	"vm_import":         "92c7fdd1ba843d0b4eda2a34d343ebd16e1ceee894991df595b7bc2e0da46c36",
	"vm_move_storage":   "fefea76a77a219a0179f00dc1766d5c5ccf183b6ace0ef52289cc97066a11d37",
}
