package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "c243f2c57ade381f2b60929ea2ad7772f8b56a0411344d9b2987ecc98d17eee2",
	"replica_enable":           "b9518e7bc140e62fe6cb9a91756dcfb76a5a8caefa88fae6bec14d5a2b866d16",
	"replica_failover_planned": "e9af3e1d7399fd5a5545867f2cac6154645955951953d4d3861a6b4f258f1802",
	"replica_failover_test":    "7c2579fa03388149e46f73dcc76661530e64f7207d6f1c8b0ff3d7b7a41b070d",
	"replica_remove":           "475d46bf40fe42ba89c3158d54d9c282edcc8ed509c91b9dee584fb753730891",
	"replica_reverse":          "6d2326ba4df785d50885482a059e90efce9d4cf09256957fb859c20a5d803719",
	"replica_status":           "2ba6d33ccfc99ff13f1d3e9881ca36dee1c77b7020c6635dc9fcc2a4fb98cc9d",
}
