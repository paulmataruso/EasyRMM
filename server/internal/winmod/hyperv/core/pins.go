package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "f7a1b418001f59c262c3df556e497132dff1dfca120175ef81fb1a10528589c0",
	"host_enhanced_session": "b010b729236b399614c8a367b0a0c19c67ebec1fc78238d8e2ab5c202451f726",
	"inventory":             "f0a81e7a4c76fef974125843b5447b375a91060db91eda5ce3d754dfb73f20a4",
	"status":                "82a6cd864f0fc7264320d499e9714c35a93360656a874234f162a57ee2b7649f",
	"tasks":                 "ba9d26e6dd602a9eb801a7f0a9679a7cbab7eb83940bea56fc1692bed18ca1d0",
	"tools_install":         "cf31105e73e5851cc324f6d90757b03f265104defc09a0b4e354b91cc4e4a348",
	"vm_get":                "763e21964a18dbb688ada7e9c548731c85b288bfa7aed0a027b7d121fc423ddc",
	"vm_list":               "5db3038cee16b4da6691d5df6eed37cd9b352f0ca72785cf80934711a5085d4a",
}
