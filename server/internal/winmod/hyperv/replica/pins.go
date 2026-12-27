package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "886228f491238402687a20316518c3d13daaca917713ef4362644bea56fbab5b",
	"replica_enable":             "14bb36df2ca5f8c805bb3f46e04fb9280963e6f681d1b926e45e46fe63b33c46",
	"replica_failover_complete":  "0cae82542b0ac0f1367c0314731300b3fbcce293a8e85502673240fbe0e557f9",
	"replica_failover_planned":   "4c4321fcea59e3d7fb5b008c88ccf7c299b46ca37859ea2d3c961d14fcc4b748",
	"replica_failover_rollback":  "2e9833c72acdf5c65121a8b185082ba5ecf090c2fe02a85c048e8e1a2c60cf2a",
	"replica_failover_test":      "d6c36e2f62834dc7e35946f43a55ddb892881946ae928011914b55a3a01e8ccd",
	"replica_failover_unplanned": "c5695b80428e75ab8d3cef2656d96a7cd51cf09c8fe9348cc4926821e55b8ec4",
	"replica_recovery_points":    "34642301043a56ff65d4975cfe103d42a5982e376ab5349b7584f5772d3f9ed0",
	"replica_remove":             "bac39b56af4151098911161cdc720592d6a6d8e5a9190c49d5124f5092790fdb",
	"replica_resume":             "1a6dfe1a3d2653c5fb53da4bbb086b0790abe8f9f4e1a9b1c90f1a92456c30b8",
	"replica_resync":             "9c0a569ed3fa3f85adc9ca86f4e75449312ea1fb9ef00b24cdd72a0adafb4802",
	"replica_reverse":            "09d28db91f9aabdd916c7cefc0a4d57f88cde5e9c934823840021a466b88d58b",
	"replica_status":             "12b0db14f7ef3026041438d1450d53760bc33eb75531f3db2e9adbd9ecb7b729",
	"replica_suspend":            "dd49cfa2d44bcd85f88bdfc877e3024b1a92dbb4912b38754458209b2c39736a",
}
