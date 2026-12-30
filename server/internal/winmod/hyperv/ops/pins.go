package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "ac36c3ac50c5e869e32143146baa66ad7dfaad71fea5463c0d0bbd14ce02a2a8",
	"job_cancel":       "a28c2edd2d1f052a94bebb4c5409c78019423ebff98c91035c3e254cf2813986",
	"leftovers_delete": "86c01ccefd062ee3546f9e6a5ed4035bac9b92e00641df2b18821751fb8cf0ac",
	"leftovers_list":   "49dd7aafaf62fd6e7048331766989b0b8ddcb931e3fe36baadca2fb3f62b39ae",
	"op_close":         "8d8786e3e8ac3d0cc1c106e3d08631b830e29f3ad0b743f081133345b278d730",
	"op_pair_end":      "ab54c0ea7dd633b167f1da76edf4388b40421db00084583874d8f43744fa327c",
	"op_resume":        "b44c0ecffa261cbe759f8fdb45e32c1c7b099cbbafff0125518b7583ee9a40a8",
	"op_rollback":      "9c8f8c85c76737c0245d12c1a2c20bb4494f893b3ac65bc3fd8e4585af6c0a4d",
	"op_status":        "0540dd7b96395f26c46a3d82fcc6874c6159cb7370c8eecb0b8263d0683c48df",
	"runner_repair":    "bb46051c87910a2dd62eb3372475cc5fd4d160d03fd1e342f95cb5ebf2743480",
}
