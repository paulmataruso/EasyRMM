package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "cbc799dc5acc6b89f01f1b897fd885cffb2bd737a8ede6eb538a0387fa5a39b0",
	"host_enhanced_session": "c07dc0c2854e82ca58eafe429160c8941cdc0591bebfd1596354b2c28a564d14",
	"inventory":             "da211639f6722b7657a4c8ff9a1d7e023737ff6d06d2b12824c3b0a351a47768",
	"status":                "a114a087d885c573d014cb1f6db4a216cf7eb09b7d08f1f902b3de3eab39d49f",
	"tasks":                 "b9d1b437361078082da92a216d2f49daa330f8fa93b74af4e2ccb91901271f4e",
	"tools_install":         "66f2628b1036763308ffe66c82b94ce69623f962048a3093e3252b6e55358238",
	"vm_get":                "4095855d55d4fe1a8cdae36f99c6935832faf17943f24ed084819e31e05b66f6",
	"vm_list":               "4e2826f8c15b251cc22804f8c9429045694e1380a1ba7113c1065a0ea17bd27d",
}
