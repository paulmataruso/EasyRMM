package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "b46b8d54c8bd4d6103d558b4a0e2987c72453180e4f012aa73d191deed230a38",
	"job_cancel":       "1526b8b4382b5595a40a66d4ae33d55f337e39cfdeb9c2de3b17baef0e3eb621",
	"leftovers_delete": "04207d92ca6443c8cd603c326043f45a81ae9da3abf8b48593412c2aec65fd33",
	"leftovers_list":   "f7a5d7ca85947a32ad4eae2fff0ec622975bb70d7c2746755ca3309b6a20ec9b",
	"op_close":         "2e959aedc0e6cced65cfb32afa36f82519331700c0bd935979f9393acd544fd3",
	"op_pair_end":      "d923059bf4511bbf03ba58af9765c541fdb93ac34a477ee31771fc417698b42d",
	"op_resume":        "b57709d021e8bf160e8a4466cddb055baf227051b2847d0c289450a5e2947fe4",
	"op_rollback":      "5795a746a72d3f5689c755eb3e90fda8df14a8713c4a846178b3c97730ae00e7",
	"op_status":        "0eaebc01450b72be192280370e08af8276538cd6a38c1d3c896caf7438b6bd11",
	"runner_repair":    "c44fd5212ab8cdef41f4baecd566ff5c214ebd73ce80f29c620764b30b8442aa",
}
