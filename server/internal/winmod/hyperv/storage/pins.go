package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "c2eef6759fab614126d6053f5f0ee0113de99c73bd8f744b58ccb2f62c7a2f06",
	"vhd_convert":    "9c728868fedd871d955ab1a639d578439fd71d785c6b0fd607630b7b72d7895d",
	"vhd_copy":       "83f645988f76dfb7eb8dad664c9062b973c8055964976aff436fd78ee3fd0b6f",
	"vhd_create":     "78026d3b75c0330c6591b6ca309c6a784a6117ed3346c066fa2eca905f0ea722",
	"vhd_delete":     "8f4ff2a3af514ccf4e24774f220a0f7c32034b597a2efdd928ae62bf6853cc3f",
	"vhd_expand":     "d2460c44605c5c05126b40c550a485da580ff9caf9e31f43e967f634dd511ded",
	"vhd_get":        "f369118484d31174eb7caf89222787670dc11e09e0287aed9397f14757ac42aa",
	"vhd_list":       "f17f4ddf7969c4b25264a3f1656f7c20c6318f12d35be3743519438c7d08e7fb",
	"vhd_merge":      "ea9b183ca39a791079a816c052bb1750b67ee3249331059af9fcd39dcd341513",
	"vhd_shrink":     "bb37b28c85731c297bd88fdd1bc2f142b7634f6b0462eaf3515b59db2cd4c54d",
	"vm_disk_attach": "6c2fcf5dc5c0ca71b0af061fb4e4554a8274a5ba3ace137414d3e0ed0e48a97b",
	"vm_disk_detach": "e830a8e5378d48e05dad8a4ee4002a98970692444c140dfe7cf83735d46623a8",
	"vm_dvd_set":     "ff0c4db50526058c9dc29e51c5f2ee51d09d7ef78791f47c3cad1752a7bdadb5",
}
