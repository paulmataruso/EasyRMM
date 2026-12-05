package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "fd9afe0435f41d571d6083c16eaca8b99f95beb9de2fde39406e1daf5756edb3",
	"job_cancel":       "1dfbb208c0fb36470a5b34ef58cda050a427a3c89fd1aadec518ee26bd690732",
	"leftovers_delete": "e9d37b3e73d7c637975b1cc7dac2b3fe098d119d4228dbe1dcc3e1e1ac0766db",
	"leftovers_list":   "45ceaa1adba8d209d77b809cae1c5847bbdf70d46debdb7a16a833d26898770e",
	"op_close":         "e64bf01b63295c62fb36915e1188896c5f47f7848b9a8584d8edf481f65fe069",
	"op_resume":        "ec4b617b950abeda81f7cd6fb37d7e797c7d0ecdf870691f325aefaa38cb21bf",
	"op_rollback":      "78fcf4cb7366a7fe2bb6ade64d076bdab3cdc38a92d749acab63270da610fd63",
	"op_status":        "6384b6b32789c567c76e794c0a6e686b15a166b354eabcd8f6fa06c26b7bdb52",
	"runner_repair":    "66b128f4f6e42a01bfe19176935ee85bd0ed8d789792ccd3049de250828adac8",
}
