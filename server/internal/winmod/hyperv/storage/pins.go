package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "c2e26cc965ab45edd9687541298e1c9a221601b8a6b66f31e201a283282c856f",
	"vhd_convert":    "1bd1ee8a512f921084377856a211ba3a3c595275d0d365eeb22c0f4fd0cc6824",
	"vhd_copy":       "b13926b1ca4ad77c0ecdfc4ab6c6f20d425b757602148a5c2775b45dcac2ff6c",
	"vhd_create":     "ef88165797c055517974675934a88a9ebc7c76a40869edbb1130ff729bc2cc81",
	"vhd_delete":     "0c8cac512700b8b2a10f1eeb3bf4821d78b5fce587d2b8c749d1aded77fbf273",
	"vhd_expand":     "f22a24c837ce06a40ac0d97a3d734be96e69fcbaeea1010efc26140d43f8a242",
	"vhd_get":        "c102317ccedb56624e2da10a8eed582939dded0efdd4c2a44def5851e7c8cb10",
	"vhd_list":       "ce585cb834fdaecbed6db821a4834c52b2e104b64d601c1ab34ba91cb8fb1e78",
	"vhd_merge":      "e70872d9787222728c709aa6e5defa6546168eb777931d99e9789b0d9bd79b55",
	"vhd_shrink":     "34ff7eaf2a36fa7e93cecfe626cbeec387bb5429374398b51749322c22cd4a07",
	"vm_disk_attach": "80590185349210666b276e122734304d661cdff538cbd8dc4645927511b03b54",
	"vm_disk_detach": "2c93eafe4159b8dc6c0ce8b8802016c2ddb846c13f694867d15034a674e0a497",
	"vm_dvd_set":     "4beda6a1105edd32e0dac58cc8abae63cbb55116ae44ce0154957047fa95aa73",
}
