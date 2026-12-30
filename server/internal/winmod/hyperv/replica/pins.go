package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "52a04d43e99dd151208c51dffbf046a8536ff5b6b2ae2330805d996809de903d",
	"replica_enable":             "67915fbdb0059252e195c3ea6ae7a330d352e070d1d3e70405bc2348f48c9ebf",
	"replica_failover_complete":  "babcdf18461f777bebb201765c0a2836dd2c8aa9fa95e22657a173d6cffeb6ec",
	"replica_failover_planned":   "4254e085653bdbde67bfb5e6cf2eee11b2d4902269c5fbe031b52210e311ec3f",
	"replica_failover_rollback":  "9c3ea49d55b1abfcb78241d51e6892aaec28c053a91ab8b4fb3bb929d3c2e6e5",
	"replica_failover_test":      "8003f2dcb17cc8932161c44173b13af7e98dad56df7d8d3d42f88ae68400eea8",
	"replica_failover_unplanned": "aabcb76679a9e333517527eaa2d7d197976317a690a82705d741a634342c4b58",
	"replica_recovery_points":    "e5c00506d8ae8b6578fefd4da71cdab5edb35790ea8d6c7ad2d32a0338cc0d4e",
	"replica_remove":             "6f84b7a5c9c23f3770e613eb26060ee368a21514ecab6dc657dcfbe8bc532355",
	"replica_resume":             "58b503128f13b74c96f71a29690984afea54c532ba58c68b22d0744e7976c23d",
	"replica_resync":             "ce97fc15a4bf8b2b86472ace697f1dc9b2daaacfa78b2abd4f88ac6c26928503",
	"replica_reverse":            "257a0d77f0056664644cdce13776a3e8cf208133272036939957a1cc8533a808",
	"replica_status":             "3cb2e698cff04c00abdfc06769179184d4d7ff5b03cbf691d0181b357b65f51c",
	"replica_suspend":            "0ffdc0c9106a6f48fd1dec9d706ca134a04cede3171263a291e17b0c86a4a73b",
	"replica_unconfigure_host":   "deee8ab5574ba8db49ba21835d5be2be6419ce2c5dd4b2575f2e5e1cf78ecf61",
}
