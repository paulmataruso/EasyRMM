package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "bebe2f516e261fd1e3a6889ebd6c6243bf562f6c29d13720ab86e74dee592f50",
	"checkpoint_create": "528b29735cb9558be2b2a410ffcb51a66a76a4112d355d3d2dc8e107c1c69b86",
	"checkpoint_delete": "55e70fc3b79a313bbaaaf50366e1291859538c6ba04c82db97206f0fc7c95435",
	"checkpoint_list":   "1b971f15c54aebbc4b93841850c3a30556bb7312d9fa5cf2692277900594d7ab",
	"checkpoint_rename": "1f4fbd7804bb970c6480f07e492f57232679e989c219dba078c251d06df70ec3",
}
