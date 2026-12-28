package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "65d21c210ab0430b5d7a4abe30d73b6ab61a498606bd26beef68466ad578bc20",
	"vhd_convert":    "080c793a6aa23ba2be19116662da3e5df01e7155ae3730c51aac06daeace2f93",
	"vhd_copy":       "69a15b586a4584d2fb3f51edb666b586aa33780228fd8fb679b51f69e00c7d79",
	"vhd_create":     "ddc70ded606a9200f1c2968810ac89e2c7fff0d98d6b904c8b47ec25bf0d9fc1",
	"vhd_delete":     "53c2b11bb5682fa25bae6742fa8a7509f1feac25273538998149e64658760fc1",
	"vhd_expand":     "2a246f4d83aa70d47eb5bb2735e232bb536fbc659f92273c67895a7b1540ef5d",
	"vhd_get":        "c8af4914fc34df883405f97334f0ecb69b0e9a7b1f09de31853288d6d809a4df",
	"vhd_list":       "0a45c4fa8430fcef67a6efc4aa4bc8a76799e042303af58cdeebc95c5a0257df",
	"vhd_merge":      "cea6ce6d9e3b0065a9ca0fc718423a52e150df20f68411678cb1889da55db145",
	"vhd_shrink":     "273e77001490ffccd9fb7c1f51a2de49dab95b324a71c978457eb515737e2853",
	"vm_disk_attach": "36c8e1c04f1c940e687752cc4ee8e27a24f04ea68711a249a1d2a8f473252c51",
	"vm_disk_detach": "780184f5db2894ea45f00210a297571dc4cbffb3201b1210c33efb2449839d8d",
	"vm_dvd_set":     "6db8c45a1e4be25df0c637d5c924cdd5f8f996d0cd67252a28fb1ac3cd66c960",
}
