package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "3a504142a0dc161ed9f4fee9bddc5365bdbdafdd96adff176cb262cd9e30d486",
	"host_enhanced_session": "906391a4d108c1d18f8aa1df4ffe267770a1864bcbae55d5376999f05a05cd98",
	"inventory":             "0dd965399e0d04ff0ecc7c97d1dd5c9fe26437a309ab49e2ef62b591452eada8",
	"status":                "a3d892f666d9965e911bd692be7f8970ee63894b0a4cdfa6c77960512144903d",
	"tasks":                 "8deac3a2e46ad3858960703968980145e83cb10c7747ab0df568b7237f5cf393",
	"tools_install":         "9f71c450e0025ad9633af1ae825d69afa6501804d062e0a04c16184746826923",
	"vm_get":                "d27c53ef32f7aa13bac0f9d445379e2c29807edbbe8d72ea585282ed738a0b90",
	"vm_list":               "dc34fbed7c103f45a697c38bfa42b7f2c61c1d9239fc3d86a334972e74c053c9",
}
