package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "02b10a4e7eddb644df2ab6eb8eb30f495793f411ba1978c5001ea5fa2de0d3b0",
	"job_cancel":       "4715123df9bdc68b211be2d439ee7ba0c72f517ea28df0ef99aa46136d81cdc4",
	"leftovers_delete": "0980771edc8bb5bb699c96dd443560de5e5f78caa9e5131587fe0d50421c7952",
	"leftovers_list":   "e0cf00b889fd32c322703e640421071d0f8a2010236775161e1d21f925ae2f63",
	"op_close":         "484630f0d0d66e291a4cdd5d96978467c1ac1524cccec21e6121912f9bda80ff",
	"op_resume":        "947b798144bf54401a1e810407444faccede88eb8107af96bb87739d8c98eb1b",
	"op_rollback":      "d341ba8acaf5616493a34ae211e41edd79e0c98fef87ced3df15ef8524a34298",
	"op_status":        "bb6d31a6b405b009729bb32929dd6f891ef451ec730dde2faf9150a3df96e36b",
	"runner_repair":    "2bc31f7187c59a47f0a5675e1a67894d14330c5661a81e3290da0b2b33f16ed6",
}
