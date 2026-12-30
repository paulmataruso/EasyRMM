package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "c006d3b3e5a770529c6086012304323d6ba9aa5621ebf1f2019c66d660467edb",
	"checkpoint_create": "eaa937d13abe9bcfaf4482ceb7708b8df78dc4e491d5fc2be3767fbe9dbadcbf",
	"checkpoint_delete": "af37517bf9af2948935114efc12c59f098a5b199ed37ab5bfda6eb7984a2c7a4",
	"checkpoint_list":   "35126a42c5105b97594cce2e034a398613d266956dc51f78e9d13c1f7b2f0ff3",
	"checkpoint_rename": "d1fcb887a14b68ca2122ead27a7fe1a72c8ded6e41fada427ef1097d1ecb4ff4",
}
