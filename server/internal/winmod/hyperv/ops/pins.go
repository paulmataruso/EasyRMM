package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "930f63b643b754ecfea769ab20c3c01845cb52620f3d27171d1d9d4c26b2386d",
	"job_cancel":       "f4ac8dcbd74396aac6faff40979c694154eaf2ae77280e48cb6a67c6d7e4c30a",
	"leftovers_delete": "2d4ac223f3974113c03b1962e982bf4e3245689f583b2deab8c3f137c3b118a7",
	"leftovers_list":   "e5e8147aa158b5e0d53b9494f9ae6933fd9f4fcc28bfe3d268b07a8d7ae12702",
	"op_close":         "30abe00bc13b7e66fa4f8913f0649cae8c5b87beda262fef82a5347e828a6d66",
	"op_resume":        "589dd14939499433d745c7a5d1ddb0f0553e2751b9b8a3a46c500923c5e04e8f",
	"op_rollback":      "65713f3e1b950cd815c7fb60246aedcc99aecff5efaafa8da995ee53cf610401",
	"op_status":        "9731405d3d57625a831c6c802c648310ef2b0bfdd57ba64f69daca191c0221dc",
	"runner_repair":    "d7a55ae0a643612365c12f4e6c35d4cffff783d666ecc4773a97dbf6d0ef894c",
}
