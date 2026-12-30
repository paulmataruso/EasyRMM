package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "af5e3d3658544daa6a2eb8204251edf808a17bc49e0eec2a241fa2275a41c12c",
	"checkpoint_create": "12081f7a71e3d001784b5aa3337362937a0ea431590554662af864f0d3085e91",
	"checkpoint_delete": "20a62f37ce6d94f066f21f2e41ce3b3c1f12bc0acf045320de0baeccef5468a0",
	"checkpoint_list":   "7f87906c5a120cd10c5d27cb24a423f57108f2d97ed9b48988db2e00b0d31e73",
	"checkpoint_rename": "4f8a0a2cc75b1907922f6d6c01a43488993ec4439ad0bd2591cad78e219bca5d",
}
