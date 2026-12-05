package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "189985de1e13d0151b81602c2574483489510e74cebcfce1b4ae248cc64cb150",
	"job_cancel":       "3d1203abbe1fac2d6ac159fa1c8f46a8632abdd5ac3abb60c532048b0b1ff2f4",
	"leftovers_delete": "cb268b5aaf23c9016e0ee2feb54fba3772311e9b3bab48d81589dc108297d70d",
	"leftovers_list":   "da08f41fca75eda8dec8526cfe317b6d2b9882a2fb535bbfa661aa713700e8f3",
	"op_close":         "68e1c9a744ab30b7cced694489944fa058d6ec005ebffc0027592b64d5bfed5a",
	"op_resume":        "1e0095360e456e18def267cf12c2f0753bebfa28d5764e1aceb29b2f5d1baa07",
	"op_rollback":      "293aa55a6171c93932bd7a247f396c2f6aa4d503ed23a32c77edd4543701f6d3",
	"op_status":        "80e7bb74d0c4dbc9049dbff985a94cf5938a9c2b36b0adcdd2f7fb847de7cb11",
	"runner_repair":    "0318269571e41dda6cfde589f34a8878fc59efe7746c0fdc94e8246006596c7e",
}
