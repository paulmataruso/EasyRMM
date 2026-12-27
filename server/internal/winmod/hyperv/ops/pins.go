package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "dc2fadfeb4d97ef4df8162b1b6e75d76e1236afa3fbf9fd30a4ddd982841e96f",
	"job_cancel":       "9a7812fec72105952071255ad5a7f5862b209bae4ab9d745a3969ff782acf540",
	"leftovers_delete": "c0518051fad17ff2f5b0beb48c4c4003f9a0502193c1ee54baa5d2727c27a182",
	"leftovers_list":   "037b9d6c9251d9e3171d62962ec8479c5996d0becb0a5a2654d14d83de2b3196",
	"op_close":         "2eadf4c28fd5005ecbfab8b2835ff793e436ce9a1b834a0b26d496e19682fea1",
	"op_pair_end":      "50c233af9b2d1b9eaa20bdf516ccb792c8a23d554c19da64dae29349c1cfcfeb",
	"op_resume":        "d20109b69916278e0fc7afcb872878f9fd84ca7fbb224f2a86bfd29c5cf79834",
	"op_rollback":      "34eb79952a47682069827a373e9cdb53a394b41cbfaaded0c5bb277d6e8a8a33",
	"op_status":        "481f6a98fd65c7c7a4769e87b7b0ba2b604bf34aae7e502a927562fbb9cafc9d",
	"runner_repair":    "0fb890f6929fa904f21f6a56ad0aada285c1394d89bc0da3c2c8d458df4ead77",
}
