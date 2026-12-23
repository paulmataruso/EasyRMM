package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "f44ff21a7dcb0a52f2fdb0b1476dec24010e1f8d6f10033ad1bb079778881c57",
	"job_cancel":       "95368a23c5bf1345034fca9927b7b30bea5bcf31dea26db3e78b6059a62701ee",
	"leftovers_delete": "007904781144725d978fdeef400073ca5beb5ad65414e3f927132f68b6270c82",
	"leftovers_list":   "43bee89f4ebd42a60d4dad426315557b2c83aa47618e16e50ca9f3db8310426c",
	"op_close":         "d0b89f0a83123e569811b857052914ac94c257207cb2f9409876cfca28c54005",
	"op_pair_end":      "cd0bd3540ae18bc62f06f021795f33467f630725a5f5ff74242ecb0e5a2bbafa",
	"op_resume":        "daaacbabb41c2390140566639a6d7f0a30924c3fe0ef3d1a917779fe267797e5",
	"op_rollback":      "df05cdfb621c1fc8ed42acd8172783ea45d013d07923b74ff46ed2f99e419c73",
	"op_status":        "487e674deac965f11931a2d6e6660dbdbae0552f2ffec1f6a1162cd10f5b93ec",
	"runner_repair":    "e521706cae33265020377ef632e7ee7abff7de70192853a3a94946e3a5676bb1",
}
