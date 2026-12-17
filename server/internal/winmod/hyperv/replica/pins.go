package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "7608f0ea0585be5b43897eeaa62486372ef6b89226bc1d61ad3105501d952bec",
	"replica_enable":           "6dcaf421593134c20a3a0a2d04b119b943775b587946e18d49598fc12047fc20",
	"replica_failover_planned": "511abd22593031819d50dad356b7e1d2c71059987d97ef977b35fdb241cb59c2",
	"replica_failover_test":    "268693d4339853d928f54a71fc3a79ba3e7707e3c4f8833a84c6663a6ddb5228",
	"replica_remove":           "62ebe450257d8abbf31eccb28e7a98699d637952b9529f29abbda565cd5aa50d",
	"replica_reverse":          "10e2732d2fb3abf66cc5098dad38394fd847b35973ceac27c6eee400b286d951",
	"replica_status":           "664009c8d753cf67533b5a80aabedfcf70d6d1e4c140a8cd6b710700d2f09e96",
}
