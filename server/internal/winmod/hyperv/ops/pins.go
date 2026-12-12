package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "d593e5550821e475ee0e2e75d59d3d2cbd2480eb4830d51ea6a3b1cb7dd24621",
	"job_cancel":       "1c2e9987649a55e2808e5e11b1a0caa03642114c0422125d7a64a0eeb9a03b2d",
	"leftovers_delete": "25eced2ce75c723c10cdf32d5f0c6367d3d246c05ec4a88cdb407795a9744c8f",
	"leftovers_list":   "05b46c0dde7ba3a37b7fbff96e7b2b93408985d084e49a8b110c377295b2c16c",
	"op_close":         "e6b40d038d5f33ebcf89a03c735a22de58af8667b3b89fdbdf9ab0e094a90962",
	"op_resume":        "1b4d9ae6ead6f98257b1e2dcbcdb10c24d052f4801be2fa187feb9a05a5115dd",
	"op_rollback":      "8c131ab02993ed5c10e657db94947bf795d528e160eda0dc292abe3713d397da",
	"op_status":        "3672101107bab5682a905e2b370adce26565dcf7481b611e52a4f0e986bac801",
	"runner_repair":    "47ed50fea70f66f537263a9311d3c7bcbb8faedbbe6177aa206181851e34842f",
}
