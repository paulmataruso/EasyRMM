package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "a860aa25e037f74ca6aa995a011f8f53e22256e1a3edcb7502377ae00d5fcf05",
	"replica_enable":           "022442e57930136861b0434b61318ae4dac0ec604734211a5325298156a2338b",
	"replica_failover_planned": "19752fc6ec18db5df3b3fc646617f0fc9fee6a284e30736218b5203d312beb58",
	"replica_failover_test":    "e35222bbdd9dfb36bd1d3cb54939e4d890235da6763fce7e55e8e021aaf08e58",
	"replica_remove":           "ab6cee64f5e202d801ef19f505915dca0fce6a7f6b36b1823d0ae19564bf453e",
	"replica_reverse":          "f7e25edf6117d62d0baa8f3001f86e2bc0a2238b145b14e94107721c59c50c52",
	"replica_status":           "63771cccf6cbd664f9f6c5335f5a28b30061d54045c51c4df8b286085688c8e3",
}
