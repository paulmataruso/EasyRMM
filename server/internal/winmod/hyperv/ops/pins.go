package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "ff3895dc706a40e10855bb1fce515ee570cae4c35a1d633ab2e41f660adc737c",
	"job_cancel":       "94909377a8eafff56f77af170b108b5d87057f4d1aa3659f3cdc1ee02c564354",
	"leftovers_delete": "6a8539ad4b95213650969bf11ed2e752bbd6d282fd54cb185340a51e6a599800",
	"leftovers_list":   "f6228997f13dccb456eff29ef53685bb2d98e0abd00d4bddb6b09b043cfa3ff1",
	"op_close":         "3e1562c05086f15ccbb9e2cd6f418211d0527a0fad5acc9601a65aa790ecca9f",
	"op_pair_end":      "cb60b99360d24aa3cb5adb450787ff0525b54e4fbfe75498ec52a995255f0728",
	"op_resume":        "45fc6e06da841ce931f361b3d8bf06051c54592da0b35d6a5ef3a2d42657ab49",
	"op_rollback":      "84426af3ef92dfef0d8c229a99c669ce3a172c350dc9081b8227d7e578c07732",
	"op_status":        "9686c30cf01f7e606f33312f2469aca7e49c2f97aaf50a29746b14fd8301f29c",
	"runner_repair":    "9a1b8b8f0b7b2dff5b9b80f05652114ad059decc061e892eac4111e34bfc3aa3",
}
