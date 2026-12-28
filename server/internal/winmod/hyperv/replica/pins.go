package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "296832e9bc2f6d83114de3cd20b68173d289664fe8ea4b592a6e7b74bc226ba6",
	"replica_enable":             "ec8fe20a8e666762a7fae7878894a9346b85d862908732fdfe4f17142b493e3c",
	"replica_failover_complete":  "531b374e39f5073b11ff880b5c51520f9d0c39cd643435d92251060982bbf15f",
	"replica_failover_planned":   "b25db810d6db1940c6822c303f44ebc5d3489f3a97d1cf4a4c29b7e03e3c1ef6",
	"replica_failover_rollback":  "e63074489d9ee3fe10a8973baff72af8e22f8b94666feb0a067bfbf8d74a0ef7",
	"replica_failover_test":      "c7fc6f41551dd6f7a9fdc19cd01cac6e08307b685b62e15c2d10ad0a55665f3b",
	"replica_failover_unplanned": "7c003cc87976280a73b2612317d02517c6cb3659b793f2cb0389042d3f6e6936",
	"replica_recovery_points":    "ad2d6121794cb7c76e973346b541d0cea03cffba36cecc69bd6cfecae41f9470",
	"replica_remove":             "d32cf277b3f69ee54c1a96a8eb660e91206a1443bb1fd10d402b1785418b657e",
	"replica_resume":             "17de14cad4826ff16cfa819bf49c895fccb10537806046ad6a3fa54ced6f48a3",
	"replica_resync":             "599e155a8a1b09f78077e9067fb8d6da8e0d2dfd9e9007e82b1b5ec66dba0509",
	"replica_reverse":            "16d14888548b82ce8f0dbd096dc1ff494fa938a999a2c10cddbbdeb6ec9266ea",
	"replica_status":             "df85bb6eca9e88767ec8c72bf21ca0f6cfd51d353f75c959a0d92a862feee4b9",
	"replica_suspend":            "da34cab1ca822b3788668da73d49d95586d928dc7c7302903e1cafcf2d15a9af",
	"replica_unconfigure_host":   "a6aa0cbea0d4c7f1458d4bc1b1c0e79f447aa2fb95ad91c2849d87dc905e4312",
}
