package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "a106ff98d690e3e99ec2d49ea4b5bf1dd3680b65d4110aab82fc376fabe7a1cd",
	"inventory":     "5d144c94dad24ac075dbd8d48667a78e0a157a32efef5ad8ec4a48456d60344b",
	"status":        "ab907bc2ddb743db6b07044c76abf939a68e0a2141ed118029d2f682c10d1b78",
	"tasks":         "d992e4d6ef281f3e7589c79818600486884af9d4fcb613881711bc411780182b",
	"tools_install": "f80a75675a0e599fd36d5e6169f478e8d462ab6dc8d533624b88f57fa9809c4f",
	"vm_get":        "ac4fe3ddf252d777c9d28128bffec8de29fa8c6814c6c22640036a3380c9773f",
	"vm_list":       "691b1a7936995a9e5a23e04e66550aceea0fefcd117aee2aed68c9b10accb372",
}
