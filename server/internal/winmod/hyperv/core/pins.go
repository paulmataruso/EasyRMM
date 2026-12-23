package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "8d083670ff7356fad3f129b361d20f69ea2fd845585effbad7b45919a2fcedec",
	"host_enhanced_session": "2109a38d4f3b4a9367bf5ab64ceccb5d849a54d53e62f330f619951cbdc0af23",
	"inventory":             "335db69a4ffec3a7c278f1a6279aaf9294d5e34baff8a745dbd8d5a85ad04ad7",
	"status":                "573dedd5e1379cc353348e73fc95c23fcba7f871a6791ea761f4b4734ff2d7ff",
	"tasks":                 "2f6dc3ebd0f87eba9905276156a8db94b770cfdc97d8945c388735d4aee80b73",
	"tools_install":         "7f30580ea94b6be3cb35eb3af238355a5e90ae067ac4ae07715580c336986e34",
	"vm_get":                "95ce8431e16e79e9c38ba95686ccb99dc5d3cdf953615e5bdee0c3030c404970",
	"vm_list":               "2e52f5569a7a0b808e777ad9597d988ae82de3338007011515baf44ccd0ad853",
}
