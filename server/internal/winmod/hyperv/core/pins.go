package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "4f0e7499d0dc731987f245bc965b8c1b689843eb757f285e39cffb73ba66535e",
	"host_enhanced_session": "6c0c71ca0ba7b709f5378871ffc9ff51d96a27cb1a7dccd09f58fbb67fac8504",
	"inventory":             "1545c2fedd04e131d52e94a3cb2ec2a900a89b07571a2e1ce39fa00d17654014",
	"status":                "3710b861af3c91f0492a001c8fe28b4f32ebd85f9c4fce8736a0febc219a8972",
	"tasks":                 "72dbd6e466c43015ee280a60dc9daadf5e3456fdc21dd8a546bdff6dbe49f43d",
	"tools_install":         "2cb52459a4a0defeb4136f86de7432c1c7ea2ddbc3c848fc68e3fb3e8803c014",
	"vm_get":                "c17a3841f676acb0ca6903de438a82f2e036b51449994866587bc3658b2e5aa2",
	"vm_list":               "fc75ef42d21d664af12957ad618947467f3d8a8e205d23afb78893134a3ee34c",
}
