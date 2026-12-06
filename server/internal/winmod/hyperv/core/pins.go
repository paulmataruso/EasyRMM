package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "325d1221b9e03df947b19091e5db3fdf6857718ab1ea15ae2389cd0f05f0cd2e",
	"inventory":     "dd239656894ef1503d177fd77fbf325bac08a2617c6ce6bb1cda298e892745b2",
	"status":        "e6e85a1d20d0a3f72d61489db8d9dc955a68d8717913be9e8eadaf1552f845ec",
	"tasks":         "d16a6b1323e8c6ff07db4e3574d40942e8efbbc651a3166d892483c435cbb5a4",
	"tools_install": "f34629a56a1824b6f4c757290fde23013b0f567064e8b0420d200cabd15694b6",
	"vm_get":        "f231ac2e0e3239bbc58f80e664e7c96392979fe64e459471fe4afe4c157b78d2",
	"vm_list":       "2e2eb5d99d4549905cf60df7b50b0d6ec227c465aa613e2e0a3389578405338a",
}
