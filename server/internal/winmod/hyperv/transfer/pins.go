package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "5c842a758a241f936fa2079c27393f1617b095a985cd7052639ba59a2de186e0",
	"import_check":       "6d9e417c145e418e4132876301f4c802450d93cad1f005ea27e5ed51232b6760",
	"import_share_check": "06743240bab793d7e033a2201f30309f4f82b3ef142c892a0a7eebca7065d0bc",
	"iso_attach":         "7a8532932324d4e0f1b4bd0130b8fc94baea28eda6d05a6d7d7eb86fb30bb1b0",
	"iso_delete":         "31477359477ee1efe04f2c548bc309c5fdca94597c028ea69e0ec8bf73603b84",
	"iso_eject":          "ac2f6acc7e1b760b93d4caf5a55d2212012767ebed97f775e74252cf5f77d2b5",
	"iso_fetch":          "66badf756e6edfee8c4b18205359c51f2578901167cb084f976a7f513524bd8f",
	"iso_list":           "c4726077ec643070b9c6e99b26dc00e6a63ed14b93f49c307d11e09e4e5dd072",
	"vhd_move":           "d9da9f870b9b37adab3a7702a4eddf4562c84a965161afa6e1680eb2dfb8ab55",
	"vm_export":          "3df40625e16a381cad539a37ea686486c145c589eccf21aad1e5c95e06f53c63",
	"vm_export_share":    "6287c81473c8d3bfa09a2e2c9dd2faa4c5cdee1cbb8dcd80ba814c7f56909783",
	"vm_import":          "fa0b2e8d6bb1beced6dbd1613159a1ea8cb6fbfa38317aac2d81babd57e5a97a",
	"vm_move_storage":    "b9ca16247935f42b3ab757eae87bdbc02a509a20232fad0d5c2c565856a37518",
}
