package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "c4ecf4efc4846cbc0af0c30b9e63cc1ee1efe1efb8bbc12164affeb7c1d3d674",
	"replica_enable":             "ed549a824ad1216f6b46ae8a10043cca3f47f9edba5f423907076d1dfb8513d6",
	"replica_failover_complete":  "0cae82542b0ac0f1367c0314731300b3fbcce293a8e85502673240fbe0e557f9",
	"replica_failover_planned":   "1c9d524e4adffcf764729bf95e21c6713f4025158a634037ce4cca91854fe14d",
	"replica_failover_rollback":  "2e9833c72acdf5c65121a8b185082ba5ecf090c2fe02a85c048e8e1a2c60cf2a",
	"replica_failover_test":      "d6c36e2f62834dc7e35946f43a55ddb892881946ae928011914b55a3a01e8ccd",
	"replica_failover_unplanned": "5f97de77be6c7ec84dcfcc753ac741a6873d660ef1e576a22c33a74f3b0ddf25",
	"replica_recovery_points":    "34642301043a56ff65d4975cfe103d42a5982e376ab5349b7584f5772d3f9ed0",
	"replica_remove":             "bac39b56af4151098911161cdc720592d6a6d8e5a9190c49d5124f5092790fdb",
	"replica_resume":             "1a6dfe1a3d2653c5fb53da4bbb086b0790abe8f9f4e1a9b1c90f1a92456c30b8",
	"replica_resync":             "9c0a569ed3fa3f85adc9ca86f4e75449312ea1fb9ef00b24cdd72a0adafb4802",
	"replica_reverse":            "9cb376fa37faa12af22c09c3082c1063becbdae33888e762ceecc1c2aee820d1",
	"replica_status":             "12b0db14f7ef3026041438d1450d53760bc33eb75531f3db2e9adbd9ecb7b729",
	"replica_suspend":            "dd49cfa2d44bcd85f88bdfc877e3024b1a92dbb4912b38754458209b2c39736a",
}
