package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "b78af676f9706dc10a44820dd306400f22ae6c5a7278570a7709aa2c045066fd",
	"checkpoint_create": "994c81ff30b2ab5ac3c88809dc43e44ba72d59f72d66eb62d3bab7b27846b069",
	"checkpoint_delete": "17f66246accca89b2505f4deef01533b1fffb21e69206a4d1ac03fe2835fdec4",
	"checkpoint_list":   "fda29e5de3011e8bdd73a51204f4650304766b78f15068d428da860f07aeb3d7",
	"checkpoint_rename": "a294152ef9a122f68cd62e867673aaa7d2986d7cba80a192316e8fa9fb54b194",
}
