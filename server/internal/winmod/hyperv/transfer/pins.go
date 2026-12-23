package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export": "00a9428ebd36545c602b28a81c1a41c33ced904d8178c75a13e98abc158fb29f",
	"import_check":      "c1932748b887106a603e51d73b1aaa0d3635f3d1a308a4fd6d2615e1f8c28f30",
	"iso_attach":        "5d4a4905a0c3da776c929f4d60051d18f61bb15941386f234b6a7dd142362ebc",
	"iso_delete":        "5cc7d06af4e7fcefddd0cea7bccaa860b600800aa17fbec8033fc13a21e50e5d",
	"iso_eject":         "457b49b84b4b7903354e20545f8f5fda0bc40d1c7161e09e1fded78e499cb657",
	"iso_fetch":         "2ee0f4c254d199fe775a3244477d9cc339acbae4cc169fdcb16a4dbe8c5dbab8",
	"iso_list":          "bbfc447f1db4dd2f300067116d85a14918e433d989eb102d67e71db08d83603a",
	"vm_export":         "ab144ca2b5ecb723abeb250a5689cd4bce28fcc2125416df7b823f9407eb194b",
	"vm_import":         "ffccb67f86187ad196b2e526f80ce9e20be0d1cde8eb4877c615f57a67e5ba55",
	"vm_move_storage":   "3fa8107aec42580c63056f285b2175700fc749843530ca438c6b80fbb7ac34ba",
}
