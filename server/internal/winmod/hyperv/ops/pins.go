package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "8dd60f583bfa223a1b8988157c7d3f059cea80ac257e3cd233a6866a7965cd58",
	"job_cancel":       "c885009e45aea875b5dfd02d40d663f3b197f8f1dcd036a4208dd723b7d995a8",
	"leftovers_delete": "13e2f0e6d93c46c34af00b1f8d2f0893786866f030a3ac6719de714c1f210910",
	"leftovers_list":   "32b64588cddddd7c3d9cbdf994cc581ab744057b723658c90131ce11c1d21e8b",
	"op_close":         "fb208770d691d4c818380826a50c4d2b1c9d063906962a5e112509dde522d096",
	"op_resume":        "6677b599666ede55ebd762177ee7b2300be124dbe53f14558ca17cc2585c4903",
	"op_rollback":      "b40f51a741503e552428d44622686d1b729f1f70f73fef63e2605e47a9c2fa16",
	"op_status":        "1176cf17169cab9fa98c80dd8a5ecdac6c27d185eb97ce2891ec228f0fa342f3",
	"runner_repair":    "54f2af3cfa9647908261159a96babe3648b24823e8a9b05eab39fbc508ce4a94",
}
