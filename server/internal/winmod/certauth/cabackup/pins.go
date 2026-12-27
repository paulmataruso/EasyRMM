package cabackup

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"backup":            "37fc8fbe1eb730fe02810e95064a7105f08c877ee78405e86355348179dee59e",
	"backup_verify":     "d596e7dc2aa5e7e071c8e9e62e9ac819fa25d63e6c49043e11d23717cebe1030",
	"backup_verify_key": "22335b457b8d636b3777f8c0248f504399192e2d3091f95032d4ddf2d2cbd481",
	"restore":           "35127dd96f5b4c58a4b528fe6f24eb5a89f5f9f044463984b6e09e7b7fb49e45",
	"restore_status":    "143c2856b9efb606477441830ee831a6503c33729b0250d6c296b1865efbde09",
}
