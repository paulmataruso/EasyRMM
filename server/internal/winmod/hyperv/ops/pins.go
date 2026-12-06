package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "bad48bd132e4f69b17f88f9ae9c1a1efc5cd0ab03e0314ff5c6a66b72f0072ba",
	"job_cancel":       "f68dc13f1c95aaa795b2aeab074a96bf839c8b49d70bfeec58380c3971d3216b",
	"leftovers_delete": "003cd5672a357eaa3c500614202817e8f936081518d4b2cfde76a3f1adb0dcab",
	"leftovers_list":   "77a18e4dc8d8af44ae414760436b29e4f23f5e2025b01a4a367479ef591897f3",
	"op_close":         "12eee94d31970dc9ae58ae322bd6d787e5b1bae151504caa3efc3ace66f845d9",
	"op_resume":        "2640a09319d2fc2164ef30ecb1680b90eb64b01e0f609be785e40445f51a437a",
	"op_rollback":      "3d1e6039fe8c62d5978c6484af08febd5c5979ccab5e9ed4587cbfb95bd9091e",
	"op_status":        "a266b43fa041f31da798b3fbacd362f590553d6df90f275c61a8f1b31cee4762",
	"runner_repair":    "cb124d0ad8cdfc8b1c660bbfc12a824af739c5c15828725a37567b0c8fe86118",
}
