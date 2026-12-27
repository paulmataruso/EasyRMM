package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "89b073111a0014ece13e662eed0960b74ba44a1655fb18fa718171eb0b770213",
	"job_cancel":       "6f0d891a2e5bb4063a6665f05ef7251324df280683aaa950aeab195939f1fe65",
	"leftovers_delete": "d4d7e72c014a79e575af443f1e207402a8dc36678b7f260746a11f0c7a3c6989",
	"leftovers_list":   "e44e97c06e15df7ecb90c1171e091746af412f49b588c00ec30139795726483b",
	"op_close":         "327f681e0b86b83c6d5cdd4e8d8e3d0fce6f8c5215dcc1ea068e2c79722c1aad",
	"op_pair_end":      "9a3bf994aada0392b4c7fd05d0608104a214641e9b9d94ec3ca10f27aa68251a",
	"op_resume":        "bb67a1f2fe4311d511d44872a831345b9caaa69a3e397fb81481887d605ff96e",
	"op_rollback":      "59daa60145842b2d98465786f385f038591bd2c64a0a20cfc1f609e17dee09fd",
	"op_status":        "71858cd43c37ae36728fe3f0720a5e84fdeb2d90c7e662aed14f36841e59441e",
	"runner_repair":    "a95a9eb97e57f29de93490916461ef622575198a3e8bf398c556ca4df2dfd65d",
}
