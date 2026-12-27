package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "c629101f17abccb93d3885bfafc4c0fc57ed5bbfb89e79852362ce82be70d3f2",
	"job_cancel":       "73e9d4a2010566f29f763ed46d435ce1cd98c862790c2f72828ce976a4bf547f",
	"leftovers_delete": "51d3067b88d04a035b757c2e16a1b15843ba94bc285ca9cc6fb3542d64231caa",
	"leftovers_list":   "ed5b49a0878b4999c2ab6d00886bc15d6518431d09341b745a2295c681dcb142",
	"op_close":         "e66ff9cd4702b69e63b75b33db6fce5afe508229337776058f93193738da964f",
	"op_pair_end":      "cf4f6d0e7fb990a7d069176e34fb2b6ff65fb7af8086df4d1cb4e2fd521a7827",
	"op_resume":        "a92993b211ba25d555500e60826e9819317d9c0c1aa794da2829432325d7acaf",
	"op_rollback":      "0d054c731ad19d8934b9745617418b26c5227798f00567751fb43c976d040c65",
	"op_status":        "2eba0035b44f59d210a30cb0a1fe78d4d21175c35c63f1a4420c478de7c65e8a",
	"runner_repair":    "2b0c81646191fef2d8654864e18fd092eca0b264e8baf76da9386591ec151d91",
}
