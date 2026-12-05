package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "4e1392a8af004b16310768ad0a33e72ed4094593d8122f04a3e0a108b5e0b32c",
	"job_cancel":       "7c373769c388b7dc92d7478c4e339d4caca0313762dec75cab69ce40b4dc46e1",
	"leftovers_delete": "045c83386649a3498d5b29ceb63c33a7d0841281e9fdd592cd46842c37f816ca",
	"leftovers_list":   "58e4140dd92dacab76bd3fc5d26f2234d9dfb9d09f7ca800b926b7943f5cb037",
	"op_close":         "36a3a6bc29838568ecd1ab0a77da45948adbaebf3ce2a3a284d59261ba60bea9",
	"op_resume":        "6909e618e1118a66919d295dcbdf74a02b55062a862f1d6bfc673d825097e175",
	"op_rollback":      "afe87c250f33218bd2bceac99c4fe231f71e47259d5a09d2f38f2996a5c0adc2",
	"op_status":        "5cd5deba817eeeeb6766add2b1891225970bd150618b4f5713ad27494bb0995f",
	"runner_repair":    "abecf509ba4760bc62e41cbecef644b88e0a37a75e296f9ad5e5c7f617280a01",
}
