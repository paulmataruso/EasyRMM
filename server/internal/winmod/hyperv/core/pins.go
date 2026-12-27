package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "015a32834d9f0214c100fd2c456665e1b725d9615934e103cadc720be8fa0420",
	"host_enhanced_session": "493996498b8a0e811e2f0db6496da21a9c1cba4396dbd0400d2f04ccbd7d3ef2",
	"inventory":             "3d7bb0c8b8cab443a36168df6e412de68ba71da97e6f3174411865a7588b6235",
	"status":                "f4ed1c93d35ccd4e9fb73ec868ad00a44a526fff9ec14a1359633bc39f449ca9",
	"tasks":                 "25cddf8cbd498e5a3cfe4bfa1a1f4a0ad23af1894878abe05762dcf9efaa1d02",
	"tools_install":         "0d6b9cad8cba3cd24b34a59887c5afde463e66111770c568c7eb5423c536c70f",
	"vm_get":                "69eb2fdcd98100bbaf319c00e3491419860f578ff5266a0e0be4849d0c5b80c2",
	"vm_list":               "a15742bb43f6ea490547cf2d44bc18b3c6ed004370977cf456bba67bdc344d2e",
}
