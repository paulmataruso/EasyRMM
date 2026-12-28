package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "29894cd6bf92c2523191b2011795328e586f1354b843254ff392a9af7bf295dd",
	"replica_enable":             "e2b66511233c8a6ba6a94f17ae34c02bf2e7baf8bd4486b46c50a71f9fc54c82",
	"replica_failover_complete":  "4405214cbd9aaeb7c92efbbbe2817a731cbb0151d9f449643378cac3069ed6c0",
	"replica_failover_planned":   "9a06ad6eb5f5253103976c4f3ef9141d12e68840845794308c5c7610220f410e",
	"replica_failover_rollback":  "255ce16760206d04657a86ea5f3ae2887e4fae3c72807f4db5e46756d8808fbe",
	"replica_failover_test":      "d5a9cb8fad874c7b2b97194ae612ccc0decb1cb05bc6464490fc46ee22bf743e",
	"replica_failover_unplanned": "1e17d5b1b7bf90d6ccf238fcd37eee93e9a1d26494249e68d115bf67b7a68d54",
	"replica_recovery_points":    "8d78ddcaa8330ade0ab74d66228158ff351b2f0f23bb6b8cc709b18b3b570871",
	"replica_remove":             "4ee1f503a76271a58c46e46bb0f9481f88d1591473cbc78b34778896682cc198",
	"replica_resume":             "4d7d0c6256a615d2db4dae5a2e001911f4f5d05b080404a9aa31df90ec8555cc",
	"replica_resync":             "9e91092250e1b84de492a86945343ff322797c4d82ce5a6a6ccd5eafe52a485f",
	"replica_reverse":            "a43cbf667a25d7fe41d2a03b2cd586ceeb19b0dfc9dbf66edf387651a48ce698",
	"replica_status":             "c8b054621cc80c0c1391b07717c769c2138f72def33a177807bc18d48f7acab2",
	"replica_suspend":            "22a2c60f4a9de6d88461a20e596dc4ae0e2447e148f8e169e95efe19cda652cd",
}
