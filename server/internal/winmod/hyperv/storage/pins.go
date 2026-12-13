package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "207a3bcb6738503d68b7992f32934b062d1863f50a6051346569570fde4cbf2a",
	"vhd_convert":    "943bbfadd463b4fb82021e1d43e4f7a5013028c3500bfb2e0bd12ec3aaeafbb3",
	"vhd_copy":       "d4728ba82faf29ca0f29a92c3ae7e5ec3a6eeb8eb1947b28ca08006fb2dae039",
	"vhd_create":     "f3961b679f99fa7a0b3ca746752d3458fb33acdc54d31ed7b53eab4bb8755c3e",
	"vhd_delete":     "8f29f5e4fe9113c7aedda2031d9ddeb111171fdeda1c1e1b7d30af7f204a5de1",
	"vhd_expand":     "f800cb1a8b884100f3de6519f755b870cc691243c4a63d7a1695710e7636762d",
	"vhd_get":        "02ca951e26eabb7770f374276c03be1495217fb936de9bae3e7816f15ab8f382",
	"vhd_list":       "bd9d4073c020be7cb7c70f52293134a6a6a27d15f55017e58464eb12277d5e21",
	"vhd_merge":      "58e8c5d9172bf28a575197be3e41826e058f4834d2d82ed509f9126e6ffc9a24",
	"vhd_shrink":     "8e6baa0c1f7144a43abaeaeb7f64b7c7cd597167b458c0b2454d08a29ffb2530",
	"vm_disk_attach": "bbdb383653e961325bc414876b2c3b59224189902796fc506d1a0b77be228a5c",
	"vm_disk_detach": "a1695a5eea5cb95a1c881ab11374b1e035ff1cc65eb24235c9c9be88758ff9f5",
	"vm_dvd_set":     "e1e63bbfd059bbf59dcef809be80d1e726646802ab75d770abb45af000497550",
}
