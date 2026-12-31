package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "af3092c92b6f48825152f2311b08ec0b59c13b6e523cf418cd4d287eb3c57ca7",
	"import_check":       "c6984dd9c039fab44e70418ff2004984f7641dfeb591c6e9b2d1701149f4e6c2",
	"import_share_check": "5a0288ce22f26443304aa0ff74ef38536587493bd01607a4e040d7d57a5e6ff8",
	"iso_attach":         "03a50e4c86c7579032532d8cbedc0a723d911d065a8cfa084561b45cfa82daab",
	"iso_delete":         "d6c13e0ad71f1d52e60be6fb13760c4d998cdd635136a3566efb6c3dcaf091fe",
	"iso_eject":          "7518640b880ee1c4f812f0f6248724f21a7ffe7e276acc42e62377d5fce06814",
	"iso_fetch":          "048f627d9476a5e773bda973d0a2210336697d6767799e6e1b1e86ddba8bc0bb",
	"iso_list":           "b4a46beeb39cc68b56108d7b751113424065e12071af431f0b4befbe189bd0ea",
	"vhd_move":           "712d269cab26a1dfc7388f36426b6e76c4c19d0b28756c8fb94538f26f7ec3c8",
	"vm_export":          "e990fe3c852d9e750819ffff891a6c7772c5771234cb7a2927c665f3549556c8",
	"vm_export_share":    "dc3741c7e2e35ffb8ef8323faa163c2488cd9ce82de7737fe8d0c06e831b2d4e",
	"vm_import":          "b79ef96df3c8ffdfd2ba6aefa44773c7b78d28963d28f8b6eab1ce51d146e62e",
	"vm_move_storage":    "393c2b6e0a2cdf14e25696456bd88579df16eeef206bb1a5fb04f5998d483c6e",
}
