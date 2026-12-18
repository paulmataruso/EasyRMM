package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "c942cead47042c3afeb2b29ef527101ecdbbc7baea62d1dc047879d7d0c6f56b",
	"replica_enable":           "c52e05b3a4bc7a9b1f69f95b3a5aa51d09892dd47f12eb57852268018ced66d5",
	"replica_failover_planned": "d0fcca229ef8c637dd31e8dfc7507c321996603559403aa5e12f8034db95b9e0",
	"replica_failover_test":    "3f3871b1b629c67dfe9d154b1086e8d786f7c32610dadc69e8c9e1f5f803e264",
	"replica_remove":           "3511bda5ea9f148a15b3a4793f0d23447fbd2dace38141b08e2728c794f49484",
	"replica_reverse":          "c958b8d3b13142e6c0c6e67634e2c8a2cbb5b3aa0e8ac01bc8584eeb7412e850",
	"replica_status":           "5f8ca3fe4fad57a5d791d8ebd976b42595bc5d8eceb22718d492290a30f57eb5",
}
