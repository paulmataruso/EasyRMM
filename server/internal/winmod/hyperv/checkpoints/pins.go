package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "4d4c83704788a8ba0d6ef4df0f8e891e05783cfe033e929ab48269e4a6dbff76",
	"checkpoint_create": "d0625c95e107cb01ad07f19c304510b9d81c5ea330a3c171a59ffee429f4f92c",
	"checkpoint_delete": "2eea7c1e63bd92f8576ca69516e94460426d3beb9b615fbc2a5abe63b3b288ed",
	"checkpoint_list":   "633ae3e50f787a1a77acd8358a0113441524eccb7c031d9167fb91a685652afa",
	"checkpoint_rename": "21924dc6ffe6f9b00773994678ff90227fb534b04b5607ee642b30e3b33e7f34",
}
