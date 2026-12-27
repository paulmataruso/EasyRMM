package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "5c8bbba7798bbcb985347f94fe625a0ddc474246c9da0f73dfcc3d478f8f55bf",
	"vhd_convert":    "b83ec337f3a3e3279db464ec44fcf7480016e70f4edc042f405fd7c5f53d1868",
	"vhd_copy":       "c422f6988fb0ed7f4358541c2d469c21da472e70c5b46b636926f2206c75afbc",
	"vhd_create":     "96fa20bd040c7a7e7b6cd0630f71c9eeae1e42de630909b6866d4f85e041ad01",
	"vhd_delete":     "2f0cc4c34e64945648c997f3422e4b3c665f9f92cd1396ae02c94e8a77e8402e",
	"vhd_expand":     "2d269083388f30b9bcb73b6c2f9dc5513e88660c406f2a9f6567a6c1d5840d5a",
	"vhd_get":        "530c7526e825cb8363eb2bb60d9b84e5e87fa6440f11e6521c905c019860265c",
	"vhd_list":       "5a4a3ba0af55a71c77b947260d98aef1ed3c9ed3f2c1b31a7ca4951d28e15402",
	"vhd_merge":      "a63ca398b01a7867c8fdd1a94ce5cf6f236d43fb15339fc50c2e30b23579662b",
	"vhd_shrink":     "21710d61d4ad6417173fd962e8e5975a612c139d81b0d9b6bf2ae190abf55810",
	"vm_disk_attach": "a7bbf5063e72519c85deca8c788253179d087ff1105450ec8a3b2feac62f4ea3",
	"vm_disk_detach": "c76385417bbfa476a5644de35662141812b8b72742f0203c86cdfd8e70177bf1",
	"vm_dvd_set":     "77978a690bb281b160f05d071ca06cbf72c7eb862fdf806f7daf4c1a83305ee9",
}
