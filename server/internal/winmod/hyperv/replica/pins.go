package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "a83c11068847491beae7f07aa880af6658b6afa35f77ff6ae700e27ceba34868",
	"replica_enable":             "9b8321a6cd5d17a65fdb1c272ca84e7186c0cad703ea3a02070c3b1ec1a6c867",
	"replica_failover_complete":  "874f9cf611642ebaf0ca86302a2b8416ed35fea6cfcfce45d57257809a79f550",
	"replica_failover_planned":   "81d4f25bd68240692df25e4b8bf8575538074a51fef97b091b2561f27a843b14",
	"replica_failover_rollback":  "f7783eb2759c5ae135648401eb791b9875138120430749a5711aaf862b7841d7",
	"replica_failover_test":      "a2484b2fbbe63b158ff3c3b89f30ba969da029f018e2cd81f310ba061cf796bd",
	"replica_failover_unplanned": "bbe213e7743748288e1045520350fb51412833bb2fc769c3a6162dc554cdccd0",
	"replica_recovery_points":    "edd75615fa58c9e7d7693feced8773e105627d773687508fd53ce674e81d8ae2",
	"replica_remove":             "c433f771f1f7d4aaeabcedf60abf7cba2b10f5ed9e4c67777a3207af3ce8aa84",
	"replica_resume":             "7719d1ffcd389fb200940bcf4a7cb6cee3d2a5c8e89f48e0a93294295fa16642",
	"replica_resync":             "ca00ae2f45b4d0c2b4191d3dd043f024cfe0d8d9976e34adb048681069b6320c",
	"replica_reverse":            "82cb57ecc9150e9608307c67f16e76d7216464c5e097a9fafccacbf15ff842c5",
	"replica_status":             "2f634c68172ae988447fc8e8a2c86473c09166f9f0306834b4596242732ccb8d",
	"replica_suspend":            "4fd481ff2baa43e9f9b3f676ff254ead7c91f4114332cdb804adf714d67bc50a",
}
