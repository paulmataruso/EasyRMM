package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "d00f89f998d58244ea0c16aa17052739e92cdd0cd28b59cac55545cb7001396a",
	"checkpoint_create": "fd25afd591d9fe4017925d960aaebd53b26f182f2988a19f83c00f52606faf2c",
	"checkpoint_delete": "d7f328ab776de8bd246eb7bec5ce3fbaf2c1cc2bd5d49ccad45a65221a803c04",
	"checkpoint_list":   "7f87906c5a120cd10c5d27cb24a423f57108f2d97ed9b48988db2e00b0d31e73",
	"checkpoint_rename": "4f8a0a2cc75b1907922f6d6c01a43488993ec4439ad0bd2591cad78e219bca5d",
}
