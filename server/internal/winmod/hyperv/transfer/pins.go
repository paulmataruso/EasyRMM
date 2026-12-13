package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export": "e385b8072a529c48f06eebb7e7756967f026069d6337ca2da3aa50889f5cdcd2",
	"import_check":      "e0d900f987cca871f8f0002543d2bcb767f1566e680d2214afb1fef12848fb71",
	"vm_export":         "90c02dee0304db608e002ed475747816d5f86eb49e66255cdf90b5b462a00372",
	"vm_import":         "6e4eb7a6829f6a139f4299f2371918dee66e725762f95d96d80f3cea5f924d1f",
	"vm_move_storage":   "79a67aa8b6b7c7ed8acc6940c1bc1a86803b45bdd992f9ae676ac455de2c5ab6",
}
