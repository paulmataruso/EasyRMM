package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "52f6a0ec8011ab52d0d378fdf4c226f3ef0210d696cca8fd866a190e83d7325d",
	"job_cancel":       "5376cc72d16bcd3fc0c5e60d8e4410ab03f5116b9b8bab488d7148cc81f9f533",
	"leftovers_delete": "31ef83f81751da39d2a91b13450f0842eb498de4c6055dd6ebf8df1fedb1a642",
	"leftovers_list":   "bb0adec19d4b80f3f2cb9a57ebef1a086da599ea5a2e179c569aa2ba6a8e89c9",
	"op_close":         "4e76975c7677c3e1505ceb4d7a4f244706ecbb11fdda8f02d901470fbc786d98",
	"op_pair_end":      "b5edb84b9980998b0b123b63d0b69cf9528da5c97c27e46fe16d461d07815c4f",
	"op_resume":        "294d87fff0eecd0e572f03f82be20d811e606e211d060aa41cf2f2b01ee77ccc",
	"op_rollback":      "a6a0cb5740637fea17b4c621920536737ba55c885e919b0a7b787e9fe59136d5",
	"op_status":        "5c161b2b6460be17b77483183429c8b2476a33904ccfd83d39ae9f8177255588",
	"runner_repair":    "593bc3f9b9e1e862e3703afe02a980e39abfc4537e5ec905531926bccbcca48d",
}
