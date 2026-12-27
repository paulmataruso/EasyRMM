package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "868f377925f22679e706e8a83330ace6f2ebb7fa7201390475b929ae0c1bc498",
	"checkpoint_create": "0c8a2ec1f99e5306f4b211a8dc58ab33a6f9a1f1733f7a68cfa0c58d936f6ba6",
	"checkpoint_delete": "f91fba291304ca1df9c6d3fb6175ec1e77cc227fa8aae645e99953ac484a7beb",
	"checkpoint_list":   "730f1ebfce4a197ad9f73bdba5ad084c52735d9779086368404d7d4a95b2268c",
	"checkpoint_rename": "6e4c05dd9b4e1060a2a676a3bb117dd5fcddc0f6b1118602e926c7bce0259388",
}
