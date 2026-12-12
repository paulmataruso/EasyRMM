package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "c678da299c96084d7a7273ef72575974cc5294edf377213c65cf315b39a96fa9",
	"job_cancel":       "81518ded996269756a87113695f57821d068c80ea627b92332fdfe815a32518e",
	"leftovers_delete": "45ad5be76fe13f6b085ce44564a0e4f25a7043b8471258fd1f36097dd176fd7a",
	"leftovers_list":   "72887660b509cf7001c82dc2791f639d26d047703a75d93e8803fbac445cd018",
	"op_close":         "860478c59d1175e6b865456886aa03c1213d25ed2f2fe3f3f746bb7dcb2da097",
	"op_resume":        "8a4ad2adacb42685a85caf540a094dade22123655fc49f074600864e84dc078d",
	"op_rollback":      "7d36b2dbe2c8e03f9a890f4434c3bbed3ff5df62ee94ee666db632c2b1065cb2",
	"op_status":        "6614d839498d38c0b8d2a3df576139ad31beda4462efc78c473a0287becdc798",
	"runner_repair":    "2c601caa14a42b877528c982e532dc46b8806d91a8229c0853c5f756d8385def",
}
