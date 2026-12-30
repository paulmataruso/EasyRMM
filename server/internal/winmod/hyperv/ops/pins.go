package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "4d99cc05fba5eef33e30c8831d4bec10463e2e040bf69cc09464ee45b92cf79a",
	"job_cancel":       "9c4d4f563ae4e82bd8833c170793b056a1adb27185d59e41208889458bd5a4fe",
	"leftovers_delete": "c5d265c27a2cdcf5e3d2d7c3acdb2a0e5d006859d8e6dfcb71959614d8c20d37",
	"leftovers_list":   "7bbd94375ffc080c91f5e6bfaabbf841f0f221f0f91d640a8a9c7ffa29e62a79",
	"op_close":         "4eaa3d9db3c74b7675cba6400c9c7f5ac72fa2aa932b012d226898f57662ef22",
	"op_pair_end":      "859faae1377d41e6d9f89df88a5c85f43636b2f176931d494829ead0fdb702a8",
	"op_resume":        "e7427a66ed8658a2311dc20caec9eb176a4f58445dd1a7c7cdf8d86f50dbb4f4",
	"op_rollback":      "a38d803f1919be81cfdf6a73c579a7ab17384e9f5465cd63b8ce134fa69fae8e",
	"op_status":        "008641eb264466a9a41673b443a1cc5d6883c7061e2ad673fba793a812e22bed",
	"runner_repair":    "2b993f84d6f9d3e377f0f2b8f7d7b23ed2d35c743950cb6e7333056cb6ea30dc",
}
