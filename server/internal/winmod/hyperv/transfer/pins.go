package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "46edb86c002f5dddec98c4cd8ec6e308a6d68035d9052a2fd22940472ac655db",
	"import_check":       "a0d358700bb5508c583fe5a9b55b4545207e67958184ae8e97261c86bf8b9af5",
	"import_share_check": "4ee48fe84ea5cf25fd0a95ede07d5f1e54eaf26b521950efd7158eb57e9785d9",
	"iso_attach":         "6dd4a9dee7bc2078b0283ac39045c3e9528e5d997e5e480eef0f792d5ad4306f",
	"iso_delete":         "424e432d211592b909d72839ebb4f3321744b6024ef400ab84fea4a0ebe330e2",
	"iso_eject":          "e0eec2da5893144557003f31812ecfd4d5e354c8e498e55af62fb69115aa4253",
	"iso_fetch":          "c00a485fe07e677e327c1998e6e21c2172b693777f19aadcbd0510a1762647a4",
	"iso_list":           "f5ef80434ce645f9ccd2b6c32e90eb89a8a7abc970ece6359f23d0fbea898428",
	"vhd_move":           "e4461c2d012275631031b0d5ea9df4fd8e8bfe2061a2596cf45564014b365fee",
	"vm_export":          "5ccbc8a6e52a0ba608e49365aab3a663cd3561cc30bc9e93dbd5fab645a0e3ed",
	"vm_export_share":    "5bb364e8f71ffc35f2b9b9d1a578868a74a6b03ed545625a93efd6128c8d9757",
	"vm_import":          "f4aed3b6644928265750ceb677435abdb98c8bcc9ae11bb5113ab7e1a2627f81",
	"vm_move_storage":    "58fb96bc47a8f313cc4dcf396e14ce79fc9b9df664f4b1c006cea37ba3acf939",
}
