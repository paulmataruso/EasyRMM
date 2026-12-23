package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "9426c24e39700493525a56a2a8f5f518646c7ba09a8202362959704c259ef02e",
	"checkpoint_create": "67f6f83f0d4ed5434478529ef2a915da0f26091bedecf6ad35ed52d2414828ea",
	"checkpoint_delete": "c661e80f0175733ee9ee4e7db7eeb0ccd6ddc0579720e4bc582853149617fa8d",
	"checkpoint_list":   "633ae3e50f787a1a77acd8358a0113441524eccb7c031d9167fb91a685652afa",
	"checkpoint_rename": "21924dc6ffe6f9b00773994678ff90227fb534b04b5607ee642b30e3b33e7f34",
}
