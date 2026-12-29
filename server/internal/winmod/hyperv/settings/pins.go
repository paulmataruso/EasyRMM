package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "249ebab0b44c082135c199540b8211413c3880c3edb973069ca9848674d97f7d",
	"vm_metering_set":    "5e34ae98c63703de4da65696e58bdf9dde864b413e33483988c6a37252041db2",
	"vm_set_firmware":    "91402b4849044d7b216ace0dbf99be098d6465fab4a721315983eedac2fc5d58",
	"vm_set_general":     "93cc9b702618df62638e630048a609d5e9f60bc27a74116a136c11f22319eac4",
	"vm_set_memory":      "6524609a157ff608c762026a27c02fabb817d1994c2fa69e6193bbdc500540b7",
	"vm_set_processor":   "ae2f3811736054dac67f2af2d688ed878a7c3b3e623ae3eb2d51284d6f65516e",
	"vm_tpm_disable":     "6ea1bc9b8bc559b7fd8c49a4a9f820a979686c3073db09d97b13a20cb118f0aa",
	"vm_tpm_enable":      "f9d1f04f5e90e7fadfba7c75dd49f7688f0d0e4e642a59cf7ec23785afda53ad",
	"vm_upgrade_version": "980fc59af78feae23eecd792d5a7477d834d82c7f1d26c3cad5f78a502f6af77",
}
