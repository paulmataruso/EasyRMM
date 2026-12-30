package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "1d250d5ab69024cbbe0bb3653fff079c2c5324b106f37d446fec4c023da1a434",
	"host_enhanced_session": "39e86540d62e16e7e33ceb810ebb7b60b7f35dd5366baf51040a9cca75bd429b",
	"inventory":             "d1c5d0d72fcabb028e43c08d3b8bb32ebe846573b4833113679e5b07a9128289",
	"status":                "e0d3bc100e22a83d1b315769a4588ddeb62f2572cee75d33118e62271cdbe52e",
	"tasks":                 "4277b30eeb0f3a6b38b45d116adc67ca72ca4e45619abb1bb149fa60a1f55608",
	"tools_install":         "ace7f6069d9b2f5a53f61c67286414d40c09d90f5a04b8a53e161533d30c82e8",
	"vm_get":                "a444eb8550df03f7ef6583d78b1a1400472d5430c46d404b4f814e2e7003762e",
	"vm_list":               "81c1328db63b1e122b06eae214e2d9758ca6ea648b5c5212b383b332698a34ac",
}
