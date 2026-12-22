package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export": "03b74c08933ad00e0785c4bf66085de72b24c9f878f3164f38ae3ab89a36ee83",
	"import_check":      "b2374fe8cbaf4a708334e91f938184d1c410fe3b7f96da1f8656d61537b4f6aa",
	"iso_attach":        "f473ef7adc0a0ed2a8ecca09b92cfc3a63a1b1e75007301d91cd5a230c780303",
	"iso_delete":        "d345fce893edd1f216a141508422ca793cb1bacaca761cf8b7aa1884920a65d1",
	"iso_eject":         "111ec5137180fb037a9d7c3679e42ce7bf2da520534a34cc4d4ef5b2f9547759",
	"iso_fetch":         "3ca21a957e699a2f30cada9549739ac0c72e38b6e92013481f9ea165f5447edd",
	"iso_list":          "5d37ec46ef8eb81d8c6705ea3c6df48fc9c1142569b6e7c2ec888c0527eb48dc",
	"vm_export":         "432c3316fa6ed902397b2ed0d3f33066debf784465fe70b7632afa36fe272b4e",
	"vm_import":         "8439ab3e9219146ea95ca3b8c09159001f2a0796b67fd4aee24b112b9e795022",
	"vm_move_storage":   "9e0f7794fe703371e5ae5c097159ea2a9532321b982a63f1b4d5e27094e82610",
}
