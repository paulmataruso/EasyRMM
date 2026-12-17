package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "48be5fc06a5075c7eccb34eb83bb2a2b1b8e79ff465fcf87366b0983fbe374a6",
	"vhd_convert":    "ee60947b9c9d0b8f47e84a07cf39fe2d512bd9e41fa057dd115c8e66d70edd92",
	"vhd_copy":       "0913c53cdb4d3bdbb5b2fed2b4a2b7b351cc51da01f508731f19953d71b0a567",
	"vhd_create":     "be5d6a292572913b7b4c44835d49f793b2e599fb67a6ad9266009ef441e5e1c6",
	"vhd_delete":     "8f29f5e4fe9113c7aedda2031d9ddeb111171fdeda1c1e1b7d30af7f204a5de1",
	"vhd_expand":     "ec96ef219150a488ad9201cb8f34c11b2c2dd4861795ca51346fe6d2d0f9ef08",
	"vhd_get":        "02ca951e26eabb7770f374276c03be1495217fb936de9bae3e7816f15ab8f382",
	"vhd_list":       "bd9d4073c020be7cb7c70f52293134a6a6a27d15f55017e58464eb12277d5e21",
	"vhd_merge":      "4cdc7ed275263d5087159094cc187f0d1f5b41ff66a65622aba2c2a683d15793",
	"vhd_shrink":     "84f0888fc7839f4eb66b2e8435df8c688e3afcc2f12229abea2f333c1a04d31a",
	"vm_disk_attach": "bbdb383653e961325bc414876b2c3b59224189902796fc506d1a0b77be228a5c",
	"vm_disk_detach": "a1695a5eea5cb95a1c881ab11374b1e035ff1cc65eb24235c9c9be88758ff9f5",
	"vm_dvd_set":     "e1e63bbfd059bbf59dcef809be80d1e726646802ab75d770abb45af000497550",
}
