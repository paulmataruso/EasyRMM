package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "7011a5ce5fc1b44f55b945cf587b020ffd27a0212e98f6c1f30fe79ccfb0aaba",
	"checkpoint_create": "f19c73a03b4b9c36497f0363301bf915301c6692b7719acd50d5388be8414e86",
	"checkpoint_delete": "c134f17c621f5ab5cf2c63bd0e6e18327754b1d2039c41aa0cca59e9408e1700",
	"checkpoint_list":   "a779b4211168deade2e13c4b432070b5bf0806dee89731446a799114784b31be",
	"checkpoint_rename": "8ef0986f39e381ee2c68ff978b76f7cbe44fec512e830ef7afe7a0344821cf8f",
}
