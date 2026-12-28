package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "cb51a882e8ccf9bbf3ab6b88bcb4ceea353ad5084d094a180ab375193f205a7b",
	"vhd_convert":    "391708ce084a5d369c83de070989a1b5e3aa03815057767e8f7ad37598268059",
	"vhd_copy":       "98205a09461e15bf55444cdc52997ffc210aaaff0459071f6a0641a0d10c2e9a",
	"vhd_create":     "95e10700f6e5ec0ec296d180839d7da654c0f129c40a69cd30a4686cee25a970",
	"vhd_delete":     "ec58c46baad2492fd1ce71527bda50353b15ab9786db069e1676c23970085e05",
	"vhd_expand":     "80ed441c1fd458ee182d1f1845d27c76552ed26b88a295d8638eb40c55b90cf0",
	"vhd_get":        "5dcab1b76afc7d65a9db976c8291d80bed1744ecffe689ade216ac9bc4804917",
	"vhd_list":       "82aff4d6ee3b3b6e5c342224ff59d4f73b4f615e48c273880e9acf0082758a11",
	"vhd_merge":      "a2d0a8c84f4ca712b2649e0dce620928972ddab3f9dfd6f4075dcc9ef27c11ff",
	"vhd_shrink":     "4cc5032025b6fbe0950c0a79dfd284012ca2066379d57f412450334f1e759423",
	"vm_disk_attach": "6f04807ebbecd480889b3e56cc19fbf1640543a2a21dbb237a72550ad5ff9212",
	"vm_disk_detach": "bb2a52140a073aeb1a4bfa9309d8d3a2eb9417a945581d7c1168a08d4c826ccc",
	"vm_dvd_set":     "efe010fe63784e9f6c1b55e99fd1edb4be7eca70ca664b1705f9d6b043805373",
}
