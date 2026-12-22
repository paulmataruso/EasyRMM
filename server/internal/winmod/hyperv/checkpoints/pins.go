package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "9467841e2f60a65b2a0f0df24437fbe77461af41a5d0631fd4ad49e07af883bb",
	"checkpoint_create": "e042dee8fe3b702b8a054e13a31fe85e02c70b2300f6be8cb8a9a572969d99cf",
	"checkpoint_delete": "4645549f1b7bd9bc378cc463ec3076d1e597ee7d89ca8e7a6f0121f0b220ae30",
	"checkpoint_list":   "dd61fa54ff49fa761dbe4014591d830df182cc0ff6919be4715de159b9bcac3a",
	"checkpoint_rename": "ac705278338b41219e4c50355a56849464883e91c6d2e74dd33ce6aa60aa464e",
}
