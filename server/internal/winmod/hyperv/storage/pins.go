package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "85f40f748d8866e29fc192da583b39afa16d1e50d14e9c23aca25e5a9c5f4431",
	"vhd_convert":    "0e85a01598676b9091ef396ddfb73ec814de45db5d086fed356af2528714eabd",
	"vhd_copy":       "3a3a839ca5c1cd9aabf8cfd6301c6871d8032cb4f297abfd6658f149db5b1dba",
	"vhd_create":     "41876baf15441fe7a96768ce760ded08ec3427db6a093ced6dbe9ac3486506cd",
	"vhd_delete":     "2530b660a43a12f5d31c46d31013bd82cd8135ef58519a5a0ac5b3280086c6fc",
	"vhd_expand":     "8746590b4da09bf440cb799ba0081124748fb54116530f6b996fd8d4d94c163f",
	"vhd_get":        "39a2af366f24f20452ac31b7df7e5c44ea05ede80dbca7f10b8a5afceb6328ca",
	"vhd_list":       "eb95a7dee84f843d9342147ef4aace1ef64068374ab59fd205e1f3c3853fca64",
	"vhd_merge":      "76657f4d96e74b12e4657cd7165933a7ca3c304ae7d20a628c57c74de8d90185",
	"vhd_shrink":     "d2ba619ca7aca2a9573f73c026c2a00cea6bf9d43080797df00a6aa6d45941da",
	"vm_disk_attach": "2c9e2df7abac1a90f0b0789396bb09e137301d7e9aabb17d841d69771066f850",
	"vm_disk_detach": "634232351eb9c16be376402f861b425c717a19d2241d2b5f036bcdd62184448e",
	"vm_dvd_set":     "cc322e56388ef30395981402daa811881e6cd8236e641f39c64a95c49017c675",
}
