package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "71f2135b09f770f63adf795e0059ded713b361e0e4fbc92452b6b9ff0d84b0f7",
	"host_enhanced_session": "1dd2c775e4d5e815ef92c00962b34ee87afd3f80a4f14a3fc03946a0aa1b00e1",
	"inventory":             "8b26ab83da6a90a03cee6b962453b1d73986654559ed59c4e4ee97d397aa9aef",
	"status":                "93b896e0c086ea393a4475a959a4fbe2bae0d706289bada508431b486bcec941",
	"tasks":                 "77a63ac9bc9a9e8937a0081166588e9fd1ab68571314d122466f63a7df64cb18",
	"tools_install":         "9a82e5a43aa415c33dd54d750438a9e31b6ec04a2c5e2f5b30b21e67d44cb452",
	"vm_get":                "246d8d1b49b870d1dac011d29f341e3e0272632304ba7b08b7bec2f644de4ecb",
	"vm_list":               "12689df4433feadbfab72866d2a6851c74a9e2d2887087a8fccb63560f9996f6",
}
