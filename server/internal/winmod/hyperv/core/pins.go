package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "db64af440289603884076e67d4ce9db4a90d0c5b29f050a2fa577941edff475a",
	"inventory":     "e7ced1ee5ee953ed5b108a06f442040bb32380b9ee32fff012b22cb8dd1b8e51",
	"status":        "ba282f1565667e40e7f569eef5406659034ef6e2fad25af62be01d65441dfdfa",
	"tasks":         "a27c449b3c27237255d3427f4b59e754527921586a7f2198c9082e2657278275",
	"tools_install": "ac7ff9abc7a4f1c9a8476bd2af348db9ddd52b62b65cf397450c8197149d3067",
	"vm_get":        "7b35153512de0ac0de70b3bc4d243aa90e1c946a45f04e2b72e40c911b284be1",
	"vm_list":       "9cffd3bb79768c6fac6a1d84edec9b704f6882a730d4920feb2ed9da55dcad15",
}
