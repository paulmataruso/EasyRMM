package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "509a348a1a9f1be02791392e3787606330b299959a5f965b41a6e397011777bb",
	"host_set":        "8900ce4cd59353a27b0418fe7f025e35d0833b916db7a4c25e2d2b655456f5a2",
	"service_restart": "a027ba1377c5f0cf528a4bb2316602f28a39d93ab97724e824f9192a2346041f",
}
