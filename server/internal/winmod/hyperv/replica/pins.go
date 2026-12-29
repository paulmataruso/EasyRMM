package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "5dd8286c03d48a1f6cc44f3f9357d9786d4c0c63cee733983ea9d3d17e3e10a9",
	"replica_enable":             "c0e11a305b341844df1970cd2f788221ff1b3cc06e347c4ff153ae7d5b92dc7e",
	"replica_failover_complete":  "babcdf18461f777bebb201765c0a2836dd2c8aa9fa95e22657a173d6cffeb6ec",
	"replica_failover_planned":   "c95438fc87e151897a510c72210ce28788f0a77081cfe5d43572dfe0c748427d",
	"replica_failover_rollback":  "9c3ea49d55b1abfcb78241d51e6892aaec28c053a91ab8b4fb3bb929d3c2e6e5",
	"replica_failover_test":      "8003f2dcb17cc8932161c44173b13af7e98dad56df7d8d3d42f88ae68400eea8",
	"replica_failover_unplanned": "642988d47e63b2d4126cfae16c84505086911a3edd2d29efe893e9c2df8dff01",
	"replica_recovery_points":    "e5c00506d8ae8b6578fefd4da71cdab5edb35790ea8d6c7ad2d32a0338cc0d4e",
	"replica_remove":             "6f84b7a5c9c23f3770e613eb26060ee368a21514ecab6dc657dcfbe8bc532355",
	"replica_resume":             "58b503128f13b74c96f71a29690984afea54c532ba58c68b22d0744e7976c23d",
	"replica_resync":             "ce97fc15a4bf8b2b86472ace697f1dc9b2daaacfa78b2abd4f88ac6c26928503",
	"replica_reverse":            "0f1e5e9c27b6cf9ee7d97ea623276ea2671ddfe505ea413c45fb00aa0f76fcb7",
	"replica_status":             "3cb2e698cff04c00abdfc06769179184d4d7ff5b03cbf691d0181b357b65f51c",
	"replica_suspend":            "0ffdc0c9106a6f48fd1dec9d706ca134a04cede3171263a291e17b0c86a4a73b",
	"replica_unconfigure_host":   "04cb0c6aad6da29c9eab54335a452ef7018ad9f4c55974c0da29ca468c2984df",
}
