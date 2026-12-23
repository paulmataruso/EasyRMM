package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export": "942ed763bc47bed42620d38c0db70d21a46ecff88ee55ca8f5b4ac3ec660bbf2",
	"import_check":      "80742c3bc9ee56c6fee9ecca60fd305614ecbfbb89baa2eaf70a283b04026ac6",
	"iso_attach":        "b884695562912be203a2d43ffdb01291c881512f3766ea53dc0ffe86fb6dbda1",
	"iso_delete":        "fe7ffef4aa8a81da77877c5d714b1045609d9350f20a540f3ea151616166d214",
	"iso_eject":         "5c39ef4d534c6ef971231b574eebdc60780d45a101e78b919590a6cc1c04ba93",
	"iso_fetch":         "5aa7184edd26864b706b6c138b1182abd9b33cf7a858da87314a3bc4a1c5a41e",
	"iso_list":          "cd89553841493e5876a79b252f5b7ae02a1930872e5f531562cbe09d35f33100",
	"vhd_move":          "ddd081a162586e1ffcd1a0be640759abb690c89a56e792f458494c4bc8bbcc8c",
	"vm_export":         "9f3c3ad14c344fd1a3cf74109d2333fd9e50bd3a951c90c92c6d11dac7b42ffd",
	"vm_import":         "e8bac93e29f72b333cc0d46b98b199f2c23a55e35a644ed16313aa6982109cd7",
	"vm_move_storage":   "c7753ecda78bc960edf55fe13f27a1be0371c69b73237196d261f12d6856a0af",
}
