package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "8dbe4eb84df1068a045481ac87d81d6e2bdf74b1fb239e397c2c90d322902e31",
	"job_cancel":       "a8b5062c528eb3eb912b03ff2af19f8b5b324697e1e35ededd36f33b4466ce08",
	"leftovers_delete": "963eece2d7cbfbe8c9629e1d0ea45fe9e51c7d2452afaf7e2b20dc84e91d1b98",
	"leftovers_list":   "e9ce4159176ce4bdf506e443a26c70b785d294fc4902f708cf0db33cd65e3924",
	"op_close":         "54b034629ca4e8e4a9678715920d67fb57108e262b04203c1eebcf6e11e72239",
	"op_pair_end":      "709dd4deb76f75d692b9669f2c0c45dda2a29fa32d8438caf84930aea1d5f50f",
	"op_resume":        "7225f20762f7510939a09cbffe61a0beedcb730c22ac6737d776aa445b7cc034",
	"op_rollback":      "3b6cfe33014babb72b7215e996297b274be92344a1c372a233dddd28b2d6fae5",
	"op_status":        "4625dcaeac49b2f0c3e58d348019dcfb1d17543aec816716e661170276437f9d",
	"runner_repair":    "66568743758c03bdebec21908931dda7eb12ee4717dc76d3fa4345ab72f5e451",
}
