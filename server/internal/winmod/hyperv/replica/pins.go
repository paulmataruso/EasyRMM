package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "9fd662e711f0c579d2f65eec96a5a65cae21b79175b9c128b6adaebfec81e19e",
	"replica_enable":           "56ad70af16d790bfc1d7a352ba36e97716b95872ebdb897b5fee2b4861439b64",
	"replica_failover_planned": "718c76972dcbe47865e5364cf0dc17c552ac9463cbfffb6cecb6f80aaf372972",
	"replica_failover_test":    "7a0bbf10dfcff7ef1363cf491b8cc5ab575a62b74a188cfc2c0906d8dfbba767",
	"replica_recovery_points":  "5da94feb61bf3065bac8ee410a0fa96214d99941659ceacb914903404df21981",
	"replica_remove":           "7e576f9db098d93f49a18637560fc945949107ed842b82fdc65a50f986b49482",
	"replica_resume":           "33ed85edd3f1cc03284f2ef43dec6841fc0f51f58814ccd6b935d60fc1ed52bc",
	"replica_resync":           "33e170c686e1ea2053a498c333f48b8b6cc26d478676a34d0104ffb2da46a540",
	"replica_reverse":          "4cd2ae094e674948505909a7cf8379507c39ab8f77fac19b86c984f82357907a",
	"replica_status":           "7be681b5f2cde619038a1a2224123ea2aaaf3fe6859ef0ee6a474dddeae8d009",
	"replica_suspend":          "6457b4ad5dca2996068ce6fd3526f8b441fd2d4344a1d0e6c744291c52b22052",
}
