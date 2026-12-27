package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "46977a74f6825adc2088ec25640d867c592765e1006d3d242c55a8872ed87d9d",
	"job_cancel":       "2ceb33f77e1d9ffc90bcb53bb3531f8160e689e5c76ae53826f8bafbc5095c5d",
	"leftovers_delete": "6a4c906a9b5216296f5cf2a5df6b4b905ccf5f55786c21057e66dc8084430974",
	"leftovers_list":   "d07471229c0a0a260f40f186f074d11303f6ed5db64ed182869d3270a8d2e2b1",
	"op_close":         "6f1f2d58515a0e7c94c39ff55eec6f97340c4b36a8ef2cdae8b11683b8210c2b",
	"op_pair_end":      "916ce69ee6e1f4a6cf0f668af934910e7046d1640566304e658f19b64c4fb60c",
	"op_resume":        "087c8267437ad2dc4c58e2c5d212b227fa71e0d87910f8134d3a2d1c734694e2",
	"op_rollback":      "5ae6cd4e5497c51260213e7817ea7093e8f37c6ea0d519cf052353d7a46fdd5e",
	"op_status":        "72c76a7f7c577b7c9ab1d7fc3bbdfade14f11d259ddec70222878c2c5652f511",
	"runner_repair":    "f7fa8d2edff1986e3dbb9da74a5453005a8e1bb7eb3163baceaaaf42c77bc070",
}
