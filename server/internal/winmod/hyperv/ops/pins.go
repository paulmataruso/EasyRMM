package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "6e83e5b891428de4aa29582d07099e1d90265ec3e9602d8b6ef62f5286fb6f98",
	"job_cancel":       "3387afaf90df3618269d49f1427508e7e0c2e89ccbb4bcecc3a1062c4eff2df7",
	"leftovers_delete": "a78c61667aaf551f9729e4b3d338334ff2657074d5da8b39cfd34ada7c3d86f9",
	"leftovers_list":   "25d1d045003f7585c3943ab6ad5af0ce2492ec70216f58bb89e3186e475fd079",
	"op_close":         "e0b7dcc6d1c49ace02aa17cc3e2bd4b3a9e13e959533a132ebbe5ea9eb51eb57",
	"op_pair_end":      "a9ca5959cda2e905e61aaa716e2a3c02994a380e6c6f15bc8a298d0164e72516",
	"op_resume":        "56c34e59e9ade3859d56f26957b5bb8bc5f04c39160c0b96db3e6a069f15a1d0",
	"op_rollback":      "c997a4a732c3569d1004466014c7aaaf979c88b499dd25645e0b6889757256c5",
	"op_status":        "7f93a2d232752d225b6454f35ca32f738437dc2c02e4d83bad0e02330e241c07",
	"runner_repair":    "7847f003985236f58b9962bfc0cfe66c3332f0524d1e7399caaa6b9428f48905",
}
