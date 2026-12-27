package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "18c5475d25f030918a1341ec49ba7e73bff890b5b334624bf0c8e5411007b6f6",
	"import_check":       "88be96ccffe995a8b3cdcebdfe28191a51c462f8a1f9ef8a34ef7a7f3e629ade",
	"import_share_check": "3d9d4da3e89a191de95752627468f74b04c7a4a74b9fd50527b7ab84a70dd6f6",
	"iso_attach":         "edc3c6cc81c8aa72fffaf1fa447cdb1116c9d91b4e545c3ee558ff0cc3ef3351",
	"iso_delete":         "f40c5aa73f94f66d8c6c92f0202dae10ace61aed3a6a35eb36b03182aa22f763",
	"iso_eject":          "baba53a6ac9d35bc5fad178fbed82a3992c095caa254daceb10590d8f34bdd31",
	"iso_fetch":          "f55660c8642a55ae71eba1a946f8ec15212057e836c9d79ebbfa55ace95977a0",
	"iso_list":           "3dfdb780db0d98e6547723cc3cf01f3db055244b28fbd77c59bca416a6abc8b1",
	"vhd_move":           "6ef3180837bbde72340defe9af16a52b31b9a98e2c332de8e336c5746ad53357",
	"vm_export":          "ae10f2239ed6b6c00e6bce4f34d36621e96cc037e695cb860ff5714c3cfa0e54",
	"vm_export_share":    "53ef0220f41e228d365ba2ee1f32a5e72d4a2c45028a24f758b44a1cf2453476",
	"vm_import":          "c3ef49d79aef70ec75b631bca6b76544293a63b412c7f91733f2fc74e7eddbcb",
	"vm_move_storage":    "001e34269f0bcde24b3d3d794f7ca67dbb4036d3fe0b13396f1e5e0e6afe8e2e",
}
