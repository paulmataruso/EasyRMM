package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "258a151b667dc3ed880e8c9d17e32c65bcebf480ee4f6d623ac2921fcf4650cb",
	"switch_external_create": "414427eb3292c67a870bc4749fc8f35c139aeb2e93271d93d7b28668619be103",
	"switch_external_remove": "b9d6b5b0624447d504e4375ae36f291e64cbbab269221584b79623f19187aaf4",
	"switch_external_set":    "3da0b1700bc110c17602b2bce37b48129077da54575a7bec69618b3b056b2ee4",
	"switch_list":            "e6a2b839441dd7b9962ce656a63ae86a0e0bbe80da2f3e32bac7a3b3a5b12bf0",
	"switch_remove":          "a12c06aa3e871a6dd75fa7a623d1eca4b05795407ae8154d6a1044898038220c",
	"switch_set":             "d93ab5a2ab3ddc3ebec2ccce082a38de4dee4c127f6c0ea9f3032764f1619c2a",
	"vm_nic_add":             "01b2ff995fe92df9fc7854498290d39d90d179a84fb644a0369bebcca8b9f0ef",
	"vm_nic_remove":          "92874dca4c7a0d438f2164ffd20bad8c053c0dfee6d5a44776bc9941271f38aa",
	"vm_nic_set":             "749a59037c38320c92bd1356adcf37f0d482531aeec582cbc062b09b4173c38e",
}
