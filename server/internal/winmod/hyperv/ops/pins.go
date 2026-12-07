package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "f477de5e68d0111149e637bf99c4d88d9181864c7a68e4760d70b356c22ced2c",
	"job_cancel":       "4758471a72055bb8a0c27e3288503fbb6d03dd89a218fac2c2474905c3d17a9f",
	"leftovers_delete": "8a223481fc48c1a53f48cdfc858925889495b8d8674a6cdbc9231894dcf3eef7",
	"leftovers_list":   "401ebb23b6bd4abce701f59262400637b0cdcec68bdc75f60c69e89591c4b3e0",
	"op_close":         "2aad50e590164ee25f7ea5722dcb3a8ea8065211a19f03cc6927939cda6f9260",
	"op_resume":        "c8fc0f22217edc1c93e42813e3cfb33910742828ca228323737bde79d6d4f69f",
	"op_rollback":      "5c15d8e7a5dd9481dec613a8bbaf54cc8b065e7a30cd72457e97ef540f362f37",
	"op_status":        "71b9f844b049fb5fc3f8b1f0eed31b3d229393bbfdfd335b9e8e4a7a631779ac",
	"runner_repair":    "02a45a2f20886e6b0e3f6a74d4347a349321718046204e7714aa10757514d718",
}
