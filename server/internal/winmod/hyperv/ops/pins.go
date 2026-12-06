package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "76087facd2bcdd931d1cc1f47f31b0e85835391759140f56b5ef8b0856a24e70",
	"job_cancel":       "834cc4cf83d4984a2f0805d921a96f35822cf6ac1cacb478dd87878a9bd7d1b8",
	"leftovers_delete": "051c2ccf0e3a8017addbd82fc4b17f9ec48797804890049ae3a973d8ce6fc8ba",
	"leftovers_list":   "065c05b8b380a246eb2bfaaf120ca6c08b0935b9c91b91f62b8242b63aaa20c1",
	"op_close":         "2cbc0d60615e85294d6c1625e3980ae8a9c68eec8ddf7f84b4fad5fae5e5c4ac",
	"op_resume":        "4f3cd2f94192ad60d35667502bb2bd073f503dc093692313146d7cd4f1c4e1e0",
	"op_rollback":      "8f9bdb913fe89c411b8f7feb5964016918411013ced1b2afdf05f082a57fa8e8",
	"op_status":        "75114e49c01c8c5bf901db38647eb9301116e268aed42339b48c80901bed57a4",
	"runner_repair":    "7eb0a98df70d6f336925e80cca35e1e7b6fa1a691b3bd37c57808323e051317b",
}
