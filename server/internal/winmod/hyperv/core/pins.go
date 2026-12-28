package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "c99ee542b2ff1a22dce13e9cfe780857c91a1eef5351d8b99cd811225c69446c",
	"host_enhanced_session": "3ac03fbe30baa2dc11fc70ce2e1700033661905744856eae510cd8cb077fd1d9",
	"inventory":             "65ddbda381f9d6037f2fb2dc6849d36cc499e1fa6a9ad3caffc013cc78e43bcb",
	"status":                "239d3d1598428a58667ce636b044858a8ad0114174555e86724eda5a0923a979",
	"tasks":                 "2cbeeafc05ea2e60412106d4480a2941474eb8dfba4cbadd85009529e9843aba",
	"tools_install":         "afac07b9a1553f4b51d90e5aa7144df3a1996853cab7e9a00756cff6fd63f7be",
	"vm_get":                "0f0a720f555a1c98f8e1dbd8d5bd16e61bd3f7fb46e08651a5ad0efc060c1dd0",
	"vm_list":               "f5593054dc8558585f502f9b1a4f578ca7f0a28ecb43ff35701caf612e2b7eba",
}
