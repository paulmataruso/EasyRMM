package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "ef612cc1cf712856d15bcccff176af0c2d908514e9f9232d53ccbf12e20d5690",
	"replica_enable":             "8383ae5efd4344b473c6c1ed5aa58aafa96301c7739db1322b3e3eec7e8681eb",
	"replica_failover_complete":  "a11d5ea666bad6784f108f91153c76f61e93bdc43212a400189bec81db7e0271",
	"replica_failover_planned":   "3f02a4c7418516203d75ccbbc29c23e416ef628e63dc75a442f308e805ac6930",
	"replica_failover_rollback":  "1c307db7af4833a512ac052512d4de3b689b78c3ae01bb47b3778d005fb16d04",
	"replica_failover_test":      "490c5d8dd5bbb7cb0148bc7f7ff1b06e34ea13ba7ab5e850ad1d88a686a6e696",
	"replica_failover_unplanned": "209def23ffb9db54fa91112d468007d78e7e70908fad10efd1b208465b0e43a5",
	"replica_recovery_points":    "3baecc0037f9309cd787f81f27fa8dff1666ffa700506639e13a2a61b752cb9a",
	"replica_remove":             "5270a9f1de15d80c078ea3616061da4f7394c315a75d751e83b3584951f44f30",
	"replica_resume":             "9ac072b64340b575a200e70574f340a7d3ac67ff946bd80a29cb3a594366039b",
	"replica_resync":             "d103f45538b85da08199f923cd531a349bb95b97226486ff723752259149f703",
	"replica_reverse":            "c395a29943cfce0ca47628399611d1c1667305669b649f6b55cbe765317b9854",
	"replica_status":             "cfaa5132c06050e95f67b95ff9e0c9ab10678421b221ca840ff66a749bd42bf6",
	"replica_suspend":            "05e9d4a5e116f472dcc3f120c64abb8996d1c5be306ff0252f8d941d0e8677f7",
	"replica_unconfigure_host":   "a7b77805950b1b2cff3c81612413cd77164a3e33594cfb9bb933fb35a83c0fff",
}
