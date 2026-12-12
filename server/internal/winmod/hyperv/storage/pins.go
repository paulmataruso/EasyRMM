package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "cedc4b6ee64dc940155b634c8675e89b73bbbb4728b30f4ccd08f4e5aacc22af",
	"vhd_convert":    "ddeef7b58fda1bc60beb49dbed35770d83cc9a9b0c891139f72f51dd65cda2c8",
	"vhd_copy":       "13db89d72c040d5381821e8ccbce366c97d8cdaabb5ecd883d57a9234b0f82f2",
	"vhd_create":     "2298b007385b04e1fcdf9689ea954b9327684715246a78591a29a786e3e60070",
	"vhd_delete":     "ce9eb5d6bf50fa98f9016eafb20ce2e1de5081de8eb64c827b9ccd3fb8a6d1d7",
	"vhd_expand":     "f291768dff9d45bc48dc9f248dab0d336b75040ceb8dce50f5a98e8fbbe8a180",
	"vhd_get":        "11a086b0b27f1c7a596708ffd7cd22e82642d3a7388f0f10e69dcf96dcc60605",
	"vhd_list":       "823e367c0681d7a2b1b6508dbbefc89bdbab419cb3860ad97bce97b3c169fff6",
	"vhd_merge":      "656d55098c45f3b71bc3c2e226178b0f92da3ddef46bc626f57c0711b1c6b7f1",
	"vhd_shrink":     "fc2cb59a3295ab5a40182f04519aeedd03ca9bdff5abc7e6ff0ee31fbdec42c2",
	"vm_disk_attach": "7d4ccdbc5fbd05e9e2f80c6f2c4f831b1bee4c7ef49a99c752b2da9701f8058f",
	"vm_disk_detach": "e69aa4ff985e16795ac75e0b3a03e402e139320a49946d2ed62eaf05b63ee864",
	"vm_dvd_set":     "68952906929bfd10638762a406c8e9a9a673e6cec6d6626cffd36e3b1620fe43",
}
