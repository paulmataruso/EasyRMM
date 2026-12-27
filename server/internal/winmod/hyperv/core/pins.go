package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "6c0b78d942bacfb63102b7daaf589cba8935efe4b61ef8bdbf25790b1e668dad",
	"host_enhanced_session": "7c2f9c97c6293551e0270a66015e9e280705f3b66e6d88c08639f3e95053cc47",
	"inventory":             "c5ce291ebedaa756f79f7cf45145988f4d747a9af142e748dc1ab2e740cd2cfb",
	"status":                "dce45aed17bbd09f4bc50f99ee7ef8f68076427ef96cd0db7f8e0bbe768897d6",
	"tasks":                 "8ebf9439ff0049e68ddffb59af2f81a49cfa61334accf2ab1bda67b8bd7af438",
	"tools_install":         "898ccb6923b18761611c3f3d9ff5dadd1b8c8117b1d23727bdb9943a26f5e59d",
	"vm_get":                "70ace43ef4f6ce1f7075452fb5ca97d124a9f5ad94ae405c3f0f931a1df1acc0",
	"vm_list":               "dd8cf16bfe6b28e96e5e9b3c6d76909c09dab925d428e04bff4fd8713c00b8dc",
}
