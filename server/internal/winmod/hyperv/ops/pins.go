package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "4fa4c83d285264519736f502f2277797db32b983fffd4f0c96d5f99dd78c6cff",
	"job_cancel":       "fdf409dc91acdaf39987eacd13e39212122ff7d6de233b9a7ae96bcd97808b71",
	"leftovers_delete": "a032dc8032f47ec49f22806b788351169e1a4eee365c6e7c18ad2d6f98e44f46",
	"leftovers_list":   "09b247b4c4a8af834790d4edf5848145986f036f1b8b5a712a4fc931db96b8b9",
	"op_close":         "644318d0f4545f1dafa96570afa1184a8602e5771ee5a4104f059ab63073755c",
	"op_pair_end":      "6e86e92d081fba075607cd1104694bac16baded3fb676faa51a6bb0fcebd84a4",
	"op_resume":        "bcb81b4b3078e5329307a36313356aa9995b9dc402b892394351ac85621f90bd",
	"op_rollback":      "2249e5f1742916a02dbce5685e4b00072758c255aa36f0e47ef832f6b35e16a2",
	"op_status":        "fe430f4b25cd2dc41836cbafaede38f9c0b5d1fe17f7ca8a21165e8408e5a202",
	"runner_repair":    "9ddb433d529d6b25249a46b302df055d647e58975a1609891436d4422c6ea854",
}
