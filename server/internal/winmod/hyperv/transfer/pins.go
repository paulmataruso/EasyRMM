package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "bf7378f150f92e44d7993839392a138e2c6088082f0f1c03f7152f489bcbeab2",
	"import_check":       "6d9e417c145e418e4132876301f4c802450d93cad1f005ea27e5ed51232b6760",
	"import_share_check": "06743240bab793d7e033a2201f30309f4f82b3ef142c892a0a7eebca7065d0bc",
	"iso_attach":         "7a8532932324d4e0f1b4bd0130b8fc94baea28eda6d05a6d7d7eb86fb30bb1b0",
	"iso_delete":         "31477359477ee1efe04f2c548bc309c5fdca94597c028ea69e0ec8bf73603b84",
	"iso_eject":          "ac2f6acc7e1b760b93d4caf5a55d2212012767ebed97f775e74252cf5f77d2b5",
	"iso_fetch":          "26895c39be5828d3d525b4ac9607a902b8fbf183f2311f36359ed2bd8da1e1fd",
	"iso_list":           "c4726077ec643070b9c6e99b26dc00e6a63ed14b93f49c307d11e09e4e5dd072",
	"vhd_move":           "34f132a8346a3862125a92121499d1819ef5cdbf3b47bf4da3dff8abe258f62d",
	"vm_export":          "650b620b61644201e5695f9289f6e50a752d7f766592f80f64f51f61b05e1bb3",
	"vm_export_share":    "4e2c9c6e90811908ec31b32118a358516901d7f1b6cb94236a3f4c549afcbbf8",
	"vm_import":          "3b67512a658a2d3f91bba5a1b718f38b145fb0c34c2a0cde0e2c4c0dbb5b04f9",
	"vm_move_storage":    "f37f476372bdc063d7ba105abd2e1f843f2a3b71f0f9895d7013ca76c6386066",
}
