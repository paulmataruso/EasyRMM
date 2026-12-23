package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "6c0a09084ab3b37dbb22f3c49b73a77b1cd0820e07c75141b71db7f67379411d",
	"replica_enable":           "705daaa3fb0533d4fec1d499c639bd581e39a795eb68f2dc3d1b324029d78048",
	"replica_failover_planned": "bda2cd19ca2380ef0fd203f85244aad888469ae663a694034f1cbdd5c11632b0",
	"replica_failover_test":    "45c98fcbcf5e493bbcb518d496cd50b429e5263205828bddd7f6319ef2c9f1ed",
	"replica_remove":           "510486c41623dd872d94ce02dadd031e1b1cd8417dab077bca28169cc265afca",
	"replica_reverse":          "d64665dc41d5bc846a6d61022aed372f8c3c855925a8b67918a29bef55b9bc69",
	"replica_status":           "fdd84269b5e3eb7bdb182a621be16b07831decc2f2ab6766bf05c9811172e2da",
}
