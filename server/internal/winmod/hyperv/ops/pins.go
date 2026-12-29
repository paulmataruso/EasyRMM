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
	"op_resume":        "4409fa7f73f67df8147ef0b83d68e8b800a0e8772d15846e06e4352102440ff5",
	"op_rollback":      "e868f9e20795ed6c15bf85b1fe662421ca8795a9745d546ad09c8bfb0cf97001",
	"op_status":        "0540dd7b96395f26c46a3d82fcc6874c6159cb7370c8eecb0b8263d0683c48df",
	"runner_repair":    "3d261f75dce6531327081ed7cf4ec832d87ea91844bcb27a86c022720f676570",
}
