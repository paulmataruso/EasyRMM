package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "94bc807f55dd253c88b3b3eda24b986844d945478f75b62e59ef37922258d2a0",
	"job_cancel":       "7850e45d6f5ced251f2f7882d33a9026b424ffa3dae4c2162d5cb8f11f4a7a6e",
	"leftovers_delete": "4af15aaa6e7d44f01c2be271122642d43890af70a681b74085f10ccdebca666b",
	"leftovers_list":   "0e96ba3f906fc40d6d8c4d9faa88e781c39c675fa06ffe5e5b3d53cf53d39a3e",
	"op_close":         "d5b2ce251609a81f658dc8d95943532cf5f59c6206850ea79f850f67bb1ba9b6",
	"op_pair_end":      "869809ab8a49bab7f36d9990b306ba2db3b19a4c25c2b51842a393e51a711e7b",
	"op_resume":        "b5899456965da3afea74c97fe1a8e2ec94489c6830942d9b8e12612c456284ff",
	"op_rollback":      "a6e8e700523f03edf519ad49d41e0499342459065c539b830347b9f97df04996",
	"op_status":        "3c0d42fd6fba53b0f46f766335ae711980c041c4eaee2348068bfae345472e7e",
	"runner_repair":    "5688c9f657bd65ab2d2fdbb5391ac91631697115829a1ca21f1edf49cfc0029f",
}
