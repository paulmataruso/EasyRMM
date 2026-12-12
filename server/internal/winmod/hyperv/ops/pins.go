package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "b4d07b4c113628cf187ef345ec2e5d9a5615d13967fedfe2b52d175961c00948",
	"job_cancel":       "7f99ff99a8c06408bf749a5eaf99625aa34da91a92f5c387ebd2621ac5cae703",
	"leftovers_delete": "e4a723dd1813cd6b013bfd1c0454320a4e682fa491ea8f419f43791cb3422d08",
	"leftovers_list":   "cfab2d7611927cb0a293beda2b42b22d3ca477e1d0245005543f25b56f6a80af",
	"op_close":         "8745629c377d7f61153972d4032b1e7125487bcf84d8b0ecf6b3356ee3e40a6e",
	"op_resume":        "a78e0bb389fb3fc84180d37ca9ca9a9205a1abb67a821e8f9bc23cb15dd47841",
	"op_rollback":      "b52fc425b2e0e8d26913b6beeef3d1c9d55d905e15d65fe2210c7a52e156b454",
	"op_status":        "5d5372023f0f3336ebe169826b3df6b870077628bd905e114d31eba33a956f4f",
	"runner_repair":    "78748946e5a98555af2f25bed2e7225f512efa2371b64a747e8372c2ba503f5d",
}
