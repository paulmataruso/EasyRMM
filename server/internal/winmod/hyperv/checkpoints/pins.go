package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "ea06e6426ee04e06f79c30a03bade657d9c0af8337cb70ef6806a9eadd928fdc",
	"checkpoint_create": "f20d29f6e31f17cf71034e58c8bebc2950cc19bae20b546bde89410ed5de951c",
	"checkpoint_delete": "9abcbbce103780713afd6d25c7ed6a88a5fcfd47ceb13f7afa933aa4ce3c6bfc",
	"checkpoint_list":   "ad586e36dbb04ee82e57ef07c454d62f8b75c0d54f5d5dfde5a6bf59dbdbcdd7",
	"checkpoint_rename": "e88b522adb93c420e94ecfa5eb51b636de266ad7d9111f93e6d2c43f554b6371",
}
