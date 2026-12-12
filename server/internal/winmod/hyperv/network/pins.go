package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create": "b0b0dd9c909a5fa7dca328f56e719d2b20f4f9a69bb9795e95483ea127970f22",
	"switch_list":   "2fc84374dae902f8b98e59bdab4287b8d9124025edef9d88938e8aa179de5e7f",
	"switch_remove": "d33fd4f180039a1657ecd5126a41bb166712a2f5e3ebd0db9ae072f11fd08291",
	"switch_set":    "4f0209f3f11fd9d228daebb401e46438fd51b9edd7600e20ea1c4287856f7e80",
	"vm_nic_add":    "1abb07de8ac05c148dc8818afa8e23cfbf3df05c369c476fae9221bfd588fe91",
	"vm_nic_remove": "061705ad72446b28495b03d6513f5d3a94e665ff24547d1ba7513d2cf68f46bc",
	"vm_nic_set":    "d8b0030ef8670ae7b655d8a6223ee3cce364118b8637cabd9c083eff3bf40ace",
}
