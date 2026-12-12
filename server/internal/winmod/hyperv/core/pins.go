package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "876cf79b4b9bc5e8e58c68c61fab6345ba6dfd4e4ac278ad8b7dabb699b27bcf",
	"host_enhanced_session": "4bc12931ac6e665fb3ab028aa5ed8281ada9225ac7c94e231ed44445fa8f738e",
	"inventory":             "da28b2a773eb4a53e82efc997742fad526de0fddf77c932b980523b8456762e2",
	"status":                "78fd5264b1dec367d5a686d955b34a4a2394b1514052805e6dfefd5d0e12df3f",
	"tasks":                 "4b0fa3f1552b50a16c949482df6c4f126de9ff835c7f2f19f1a1c2967535e788",
	"tools_install":         "7f6aba9dcf5d9b5c100a1578601d74af83b32a4d96b0782864b15aadd2ae22c9",
	"vm_get":                "f42125e7dcd42355acb6130fea6e76f31278498d383b19e70c5a55433d6c7f1d",
	"vm_list":               "59c079a91e0a1ac55b61e40d24e0f649b8e26d38550bd2b19726ef2c7d51b900",
}
