package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "f994e90e7d0855c7501bcc1fc672152a8f655a07ddcdcdab302528fa740faa7e",
	"job_cancel":       "522c967fefd8376c699413d83198019c017bf20dc638ec6ef689079fac490763",
	"leftovers_delete": "d721cf8f26c6105f696bf671e67276294d8bb06f11631c56065843711ea41c89",
	"leftovers_list":   "d7f1a7140b2c950a2acc30cf6f102dbd664cb3f386b7022fe23abe326439dd46",
	"op_close":         "2cfe38cf09ca93c737853ab4c011355dbb41f6c6b097ce06d60eb668afcafc3a",
	"op_resume":        "34bb0da6ad54fe5436a106d1ffd36b43c391df36676c9195b8b8af50059d0f78",
	"op_rollback":      "0ca27dfea8fe5039e542c3547cdb67e1432fdb285285376dbc1ee1220a5d4845",
	"op_status":        "d22c1d2998b89b78acb0dde9a6b2317b762d2a509ff5e4d411d228b291391d04",
	"runner_repair":    "18f9927cfe28fc7bfc18c3ce08844dcbf546c161308b8b7ba5ddb28be8ad8201",
}
