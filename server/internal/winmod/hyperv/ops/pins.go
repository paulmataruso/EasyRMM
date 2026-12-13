package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "b5ca183a8c3261807bcb21af97b67cc6325d648faca795140ec2432eea1436e2",
	"job_cancel":       "0f01d294271960fed44c37bc20dc4f33145281e6eb4d0a88c03ea23a86db79e6",
	"leftovers_delete": "8f34f408c13a6c6013e83c49fbe0c8ff90f9602cae2220c37ef858f63730f32a",
	"leftovers_list":   "372f6352a4034c8f8a22555fc4a629b3b13dc768d340677c8ea7d3698eda2b1a",
	"op_close":         "bf558dcfb95dc3bf3edeebbe7c57836982207673eb45d3f02f6a63ab424689f1",
	"op_resume":        "c44c93576a0348e61e0b4e59b432b279d2535d9e598abf6c76ccec1ce9b7340f",
	"op_rollback":      "4a27d3b3f7c690f549b31647f3029d9f000ed344a3b1a9749d961325954a6d95",
	"op_status":        "987184b58d96eafc1b204b03fc33488cbc94e0e0b0a2734ce7afa80d3bfe322d",
	"runner_repair":    "9a4c8b14e4376cd7007493c80e6c273f1495c7dd8e8b607a9f3169a879bc425b",
}
