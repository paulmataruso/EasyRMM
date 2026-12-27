package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "323a51fb99ccb2efa7e9cb5f061c2b1b7b97e78e8b9418722e8c53a764e72914",
	"job_cancel":       "0295974a803faa240b23df6919edce710613a53e49550bab9969f3cfbbbe2894",
	"leftovers_delete": "157dad4c6154272211584fd6a935c0dcc0d4ea186b2c3d3a2afc254bbc78f9b0",
	"leftovers_list":   "96cbf71dd26fb01b3d54cf4ed87085c3a170bff05facd592eb5ef0c2b0dd3852",
	"op_close":         "2f5c738dce0ea7c56f276fb31733f74ef3583216cf422a5369d0114e12733fc0",
	"op_pair_end":      "4ade3751d646b7616191c17af2ccd71b23b6528d02715e35df0e67846c5e092c",
	"op_resume":        "0b08730e550b1aa06ec49a0f1d8b1f251af0231810ca32462da89f63083aa7cf",
	"op_rollback":      "ed621fd071226cd023a38cd1a0f6cda354d7beff964629df20cb3c7fc77ede14",
	"op_status":        "688ca3de365fa64cd28e702dd1fa4c6138823ab8ea3d122bd2da4a05784cce67",
	"runner_repair":    "e240cea6e34d4d29c9373d880ad5dd81079e1e59beaee75a095a0e7dc79e2293",
}
