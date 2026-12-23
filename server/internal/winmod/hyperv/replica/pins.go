package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "85240793c68a6b1be0d366e545d2d090dc6bad125cfdc3da58e8026e7b0971ca",
	"replica_enable":           "4636c9fef5d9aa471684dbd634a196e370c1b1123bef66c847f4ff094b0981c3",
	"replica_failover_planned": "de63798ece23f4836e2544227eb4080e60af0b93af7dbfaf2c61d2d94dde597b",
	"replica_failover_test":    "0bae79e04b2b1dc80ef87ef0e89c5b391153604e47e53309608a3af2156d2f35",
	"replica_remove":           "2272446cb1e5290ff9bc06048d952b8d9c1c400db8318062fc023378b700c31f",
	"replica_reverse":          "2d5a025211f46ee21af13f46850989e0c2ca1ab897b5ab2cad86c282e4c985ff",
	"replica_status":           "481593374769fa701055234fe5a57f6c40be2348d523e8e18997d0d645cbf2f8",
}
