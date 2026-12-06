package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "a7a01e1ec674d5e447814f966a4a1da5f92f9d3c15478a27506f84370e6bd8e6",
	"job_cancel":       "9ed7b126fcc96a48a25a3580febea19cab59477877c8008c35b3daebe0bdb956",
	"leftovers_delete": "7c65169bde048e5af52e8a67fb1e3596d72f69d3244f5b62a3db15ee90b6c4f9",
	"leftovers_list":   "c520b1a1127d2c8d12bebe0306555acc460bcab2d77c400587d77d3864227ae1",
	"op_close":         "e61cafd8dc4f52b288efd0fcf8ce6c763cae1caccca9cee7ebddf977ef497263",
	"op_resume":        "b6144a35f8b08db0a521ebde7f98dfb4ff51d6249df707615f655483f04d7425",
	"op_rollback":      "c088ba99dbb6690a2af2e69cd32d0fe52d6568dbe4d22a839412e3f0163e3a69",
	"op_status":        "54908dbe99dfc7e4d252f1616cf0aafcebc9e3f032570b0b4107b96637daf0c8",
	"runner_repair":    "d34e1845d8c7c13c162cde5d5759c9daa8cc27e89198c215f9e1acd4b5fe2c5f",
}
