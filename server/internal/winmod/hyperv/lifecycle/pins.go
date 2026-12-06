package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "2159ba8e030ad5c9009fe42243f9033b739afd0e5418e89389d480863a7d5da6",
	"vm_pause":    "c14acc58a0199588c91c49eb91bda85d0edf6e80ceeafa00165d5f24656e01b1",
	"vm_reset":    "e2c8afda21fba8ee54a8dcad774a15362155534a2127de2227474b97e866c7b6",
	"vm_restart":  "9d9549da39989adb66d28a147ee7e59f49bf828a043e52de8bf46e068b5c29fb",
	"vm_resume":   "e74ea8f70090cc4c2bb613f2b8e012f6cc2f3d1dbb8886057202dbf5fb5148cb",
	"vm_save":     "5d63150a355dcb62afdfc58f3e3dcac4bfe2e5a22d10d14175a9ba4b75bd196e",
	"vm_shutdown": "ddbd5e05edec6890e2f1c4639d113877bc7ab55926dc6b44cc57aa897ea25201",
	"vm_start":    "3bedde891f73d4b48806df2add2e76af595f3d84ba0e392cd06d7eb3cc7f8141",
	"vm_turn_off": "d5941ba5cc5066f5a1b3761682f52053f0eb3c3c783c5d929d53da256f923222",
}
