package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "10eaacd1418218540c6e3e6c21263e1b6d2effbd611396e2755da0a49848a4e1",
	"job_cancel":       "c8b987369b1dcbd4c114d50a2104c9b2dd3cbacd8887f106085a0adf799acd71",
	"leftovers_delete": "f0ac37345f8155ae8c5314e54bb426df549c81a39d74e4cf56bd8b02b5f09985",
	"leftovers_list":   "f499c55bf906c41cc0bd9671ea06729dca58eb763328bb517d3ad7740d7c0b60",
	"op_close":         "b022930c15bbf180157cc6e4c1d0d77b862d072828234f0585709c21b83bc14c",
	"op_pair_end":      "9fd0d80a942105f7b65048ec8087630407c550dcde45f015f55cb57e1bc6d17d",
	"op_resume":        "5641c65be7a649d427d94daa30c42fe335400cdf7cf0d514d883c7e6e53aaced",
	"op_rollback":      "9fc52c623c0c12e26881cd7a6bfd2fd9468cd425ea4d66ef107fd2a7ee55e468",
	"op_status":        "df94e1c0db8079449a1100492e5c3322c569cb8229f04c277254301513e9cee1",
	"runner_repair":    "5c5825ddcfa4d215206a6224a327defef4bc10e0713c9f047ac60f42e0feedf3",
}
