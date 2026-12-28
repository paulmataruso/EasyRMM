package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "53263040be5a8d3141192c7b5bc62b458b3a1212b2f43406bfa6432dd6b16d30",
	"job_cancel":       "c26f2fc42943bf1e13d7be46374c546f2bb6b08703a7e4b9cec7e13429f85935",
	"leftovers_delete": "464df81da076ba22412f8001afa587f13df3887355ec323bc199fdbe680f1187",
	"leftovers_list":   "f2e0d08ebb7f39310afd9612dd5584bfa030512da0e616e0a1532368ad602fb0",
	"op_close":         "9a3cd6e2db00c1bd13ec0cf16f46cb8c58a9715da5cbb584749c61f24885370b",
	"op_pair_end":      "c60b3184e20b6a37d0d3ef4e3067ae1ecc999f7b74fc208775f18d21925c7ae5",
	"op_resume":        "37bf3666c40338a4bfc0b476b42ddad69e717aef87f887fbda4a25c8e66656b4",
	"op_rollback":      "15ddf93558711d118a42429bac7109f761bff41af2944e88a478b4f8218fd861",
	"op_status":        "58a032c810e7e1e608e160b9a3d721c11ee1badfa8f64b7752d225d2cd725811",
	"runner_repair":    "c585c34e146be90743d0ac1015ce869de3fe4e03bb8669367b57d4b48379360e",
}
