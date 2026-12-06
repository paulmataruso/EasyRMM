package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "f477de5e68d0111149e637bf99c4d88d9181864c7a68e4760d70b356c22ced2c",
	"job_cancel":       "4758471a72055bb8a0c27e3288503fbb6d03dd89a218fac2c2474905c3d17a9f",
	"leftovers_delete": "8a223481fc48c1a53f48cdfc858925889495b8d8674a6cdbc9231894dcf3eef7",
	"leftovers_list":   "401ebb23b6bd4abce701f59262400637b0cdcec68bdc75f60c69e89591c4b3e0",
	"op_close":         "2aad50e590164ee25f7ea5722dcb3a8ea8065211a19f03cc6927939cda6f9260",
	"op_resume":        "2b698087abca8819679cc4a8f08298220759616770e99ec628bb0bd7ee69ec87",
	"op_rollback":      "0d476e3356b7797391847dc6b6e3fbc5127ee8b4219c467491488bfe718d1f6b",
	"op_status":        "71b9f844b049fb5fc3f8b1f0eed31b3d229393bbfdfd335b9e8e4a7a631779ac",
	"runner_repair":    "5456a5161a48b97c80e40bd1fde8e7ec26485c5894455e21bf2209de019968ce",
}
