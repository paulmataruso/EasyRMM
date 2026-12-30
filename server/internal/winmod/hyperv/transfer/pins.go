package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "91f96250f100e0e873e16f3c4daef15a357e4750cd5f72571f247d2fa435ddb3",
	"import_check":       "f3bd7c7dc697f4ed1a604213c31f71e8f893c5c9fbad15db2f8c5809aefdbfd2",
	"import_share_check": "21cdca9961217beb2723676d1e319b639990c93483caf8091351c5e01200630d",
	"iso_attach":         "6bc3c439636a84448196feb90aa0558d6d0497c5cb9efa1670d8474ad2ef6745",
	"iso_delete":         "f236d7e6ef51637d0de9fefb813c1ac6f62f1d6555fd897a047e198774acf8e9",
	"iso_eject":          "723385909b1080437bcfcbf0db87e348d68af041e23c552a3be79bd4cfef0fe4",
	"iso_fetch":          "3bff24b22ed030df02ede1f0c3b56ded284f84b83f9bda246edb06733ffd1ee3",
	"iso_list":           "2102e4391cb8a08387f111172d5164653e602a2b896e40a5fb472ab36804c326",
	"vhd_move":           "9227c2a54912bf16ba659777e5a6b2772bbe4d556b24d81df4c610a9598e982c",
	"vm_export":          "4dc0dbab8172aa7c2d2d6f267a7e104961b338ae77580073ab8fff60bf319f54",
	"vm_export_share":    "0c146ecb950d8a93989c3f65d425d5a6495ec37645b2f14a447413f6f5f40cc5",
	"vm_import":          "59937124133760bd51009d157103970ce133d6ba3a4fc488e73487b44d33f1a3",
	"vm_move_storage":    "18b1acff04363fbec64aee3bc136c1d0b2981e36889eee54b959b90b5571f0cf",
}
