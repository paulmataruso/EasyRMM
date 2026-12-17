package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "8ebc9bdb9c14008173483237a5a76ddd8fb8233dbd376434cc47fb5b757d5810",
	"replica_enable":           "87595ca021d205ddca348b3a98f80627446b8cebfc7b3d93c899a33c9321902f",
	"replica_failover_planned": "3f1ef8ee020a984b65fa37c6a09ae9ea3dd5d4c8d58ee187224df93cb21dc889",
	"replica_failover_test":    "268693d4339853d928f54a71fc3a79ba3e7707e3c4f8833a84c6663a6ddb5228",
	"replica_remove":           "62ebe450257d8abbf31eccb28e7a98699d637952b9529f29abbda565cd5aa50d",
	"replica_reverse":          "a340a429b673334d4ce778f4b88ea8e2ccdfe3f2009bce86839808a7a9ee340a",
	"replica_status":           "664009c8d753cf67533b5a80aabedfcf70d6d1e4c140a8cd6b710700d2f09e96",
}
