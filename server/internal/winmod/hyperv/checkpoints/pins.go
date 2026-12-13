package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "1bd6c90a012fc9964571070880b8f9ccd4eec29fa6576443db4b18b8777b36b6",
	"checkpoint_create": "03313f49f7b93b66993f140df2390fd1a843c3bec606a274fef389f30a37db41",
	"checkpoint_delete": "1edb2a829b7daaa5cacfe5ca9abf63f0821b19043c0ff0ec5b1c0901d965aa9f",
	"checkpoint_list":   "1b971f15c54aebbc4b93841850c3a30556bb7312d9fa5cf2692277900594d7ab",
	"checkpoint_rename": "1f4fbd7804bb970c6480f07e492f57232679e989c219dba078c251d06df70ec3",
}
