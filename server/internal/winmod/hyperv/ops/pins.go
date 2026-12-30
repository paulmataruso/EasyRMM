package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "0286702e5731f31fa159402fc03c3b207d1628ce9a53bc11fc214bcb1254f60c",
	"job_cancel":       "cb9db4c0e53e59d144a2ef2ac31711a890c23c75f9e6b51df284e4d2b182cd1c",
	"leftovers_delete": "2fb8cb3a1e1d6668928a6d257161db3476502ade675fc51e88e93f4e7c34b64a",
	"leftovers_list":   "d8df60e9c54a35700c02161155fff9a48c1ee818c010745f28604514b164f3e4",
	"op_close":         "3f2de89935da1d8baa6e6222dead9ba4b70970d8ec7294bc75d0e7f59b70b001",
	"op_pair_end":      "97879cbc7430df2216339d7f0fd2d38bbfd081fba931f6f853a4283a29d777dd",
	"op_resume":        "a140cd4581a0b86ed9f93373c493d047c0ad3238ecaad9cf5c02e219b5a9e64d",
	"op_rollback":      "9f69b6079714a583713b72bee97400e9016724017ab1758b0eba0ec5c7d1dbe9",
	"op_status":        "51d05df4a9d4b07233f9d5fac74c0d16322fbc01fed0c1e1a516ea0136513054",
	"runner_repair":    "d27ec367a6f69ac51ce878b9aa479e1de735c8f52474feaa508a88176223de1a",
}
