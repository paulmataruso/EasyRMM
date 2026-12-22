package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "c4f2787b82b6974b2791b7a44b3c16715244d32e2215db1adf4c3d60213d48a5",
	"vhd_convert":    "71894774a6746e6b4ec0d49afc7f92015069cd3f4cdd3c1473c750a03eef5ec1",
	"vhd_copy":       "e55864756a00a5711c44dc80e4036e1f40f4bab614282a06069c4a77bbfcb24b",
	"vhd_create":     "9871e9f6bf230fbd9d371cb3dda06afced0131d9acfd3a55b16fa05c95bd4914",
	"vhd_delete":     "91abf89d9d051a4c87235fbddab91cad7931c8d836c94a4785706d9f010fc095",
	"vhd_expand":     "a4806480e8da9e4685b1b39ec0f3029610f3e3391363dea7f85c3e572ef55489",
	"vhd_get":        "b2b190fd1a044d56d483b9e8bc566e7bcac65eecddc5cd046c106de64b0d8ffc",
	"vhd_list":       "0a51d3614a7dfbf89cb8a4594217e8a165483adf2de11325a2f2ca537701c022",
	"vhd_merge":      "0295890fef75b4cf36234fa52f070d81a92262e7e4de91c33da96e14c0d2f143",
	"vhd_shrink":     "59f149dc078b2d24868d6c0b77c1b6af08e3d8627a5678c21f482936550a4bf2",
	"vm_disk_attach": "d2f676ab4c5396bf6b5a150451185a24a6de28dcd8236ba89217f0c410670c65",
	"vm_disk_detach": "a80496cde54badf5cd9c6f7b08258bcf3f0f4e4db7d7c03aa79bf6dea9ee9fa0",
	"vm_dvd_set":     "a842cc8941c0ab34d5dec59fc7dd2d165fcd56aa6fcbdcfe7c952d38f195e4af",
}
