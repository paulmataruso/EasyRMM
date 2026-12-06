package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "e33ce8cc8ab053b56aefed89fe06c69b262c75efbf88f3ad81f44aa31c775f14",
	"inventory":     "beefb0248ceb282c35497e4adde17f0cc4744be82bc97fff2642da648c11617d",
	"status":        "42cdc2867404e36cb1b73bfc0a1f06d8c77bb0566327a78fca45bdf735e49734",
	"tasks":         "ec1b7657b8b51cfbf09fa18275c809c42c036391f0941e77a3ef492712987aa9",
	"tools_install": "e15febf8ae93380b12a06e9b080c27ba471d122f18b3e95913bf1ffac5f4bf41",
	"vm_get":        "5ac3b3c04f7a24b54465c1b1c12698d34dba8e63e997c03636f30813570cc1d5",
	"vm_list":       "b8bc41867fe2a70541400f99bbcc7fb1f1747e7761087696319f7e25f1dd31c9",
}
