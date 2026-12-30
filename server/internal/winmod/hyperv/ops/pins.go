package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "b2c2bbe44f6483998b5a941252055bfb6fcc5148a531f1fbcb3d65eb00ce9de1",
	"job_cancel":       "7274702f776b6a16061137da9fae8daf85bc2ee26272de70e1779ef223f9b69c",
	"leftovers_delete": "c62cbcffaf771904a07b72664d1c18b0c7836bbc121217394be6cd8ae512be46",
	"leftovers_list":   "32aed10418a8d6b6a443f12fd066e126570703ca7b025242cd876b1620aa567a",
	"op_close":         "d0efaf5537b9a4c3d9d6347004aa3984eb88524c52a8c8d4f3684604060f60c0",
	"op_pair_end":      "d1764f7e4489d1830a36947f5e9ff34bc752c3dc9bea88778eae578ab3ec9fb3",
	"op_resume":        "777f56b556495c58ef62e4f8a6ccd03917577eee7d0fa7c44dbe921d91033833",
	"op_rollback":      "f0b109d27a77b467a4438584a1d662062f39ab09d99727952ecaac6bece179bc",
	"op_status":        "62ad1cb857c4615fdc69a755f43daa115e2cce6efb1945a0be598f6b1e19d29c",
	"runner_repair":    "bbc54532a32e9f0cf787f994d45df6a4de2daf80d68d859d377b029ff72719c2",
}
