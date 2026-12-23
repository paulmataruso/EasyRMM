package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "8f669f20a6bc5c2e454525c4fa92a1ed526de2f0370ce093fe7cf1aa4721855f",
	"replica_enable":           "c7eb7d967e450ce38bc40d232677ff256b6cf19843a38c37c93208ee9607d88c",
	"replica_failover_planned": "603702a089f06ff65df3519d96950dd51b95a8aac0ed1d6a8c2702ed5e2e2697",
	"replica_failover_test":    "7a0bbf10dfcff7ef1363cf491b8cc5ab575a62b74a188cfc2c0906d8dfbba767",
	"replica_recovery_points":  "5da94feb61bf3065bac8ee410a0fa96214d99941659ceacb914903404df21981",
	"replica_remove":           "7e576f9db098d93f49a18637560fc945949107ed842b82fdc65a50f986b49482",
	"replica_resume":           "33ed85edd3f1cc03284f2ef43dec6841fc0f51f58814ccd6b935d60fc1ed52bc",
	"replica_resync":           "33e170c686e1ea2053a498c333f48b8b6cc26d478676a34d0104ffb2da46a540",
	"replica_reverse":          "a414434c83364da872b7540750ec635d113c3dd5084b7cf43d05605a9ba3ae30",
	"replica_status":           "7be681b5f2cde619038a1a2224123ea2aaaf3fe6859ef0ee6a474dddeae8d009",
	"replica_suspend":          "6457b4ad5dca2996068ce6fd3526f8b441fd2d4344a1d0e6c744291c52b22052",
}
