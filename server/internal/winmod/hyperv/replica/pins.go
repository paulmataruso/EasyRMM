package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "bab4586d6cd8f778f1f651162eada349f0e525a6fd8697606d54ab2daa0a5097",
	"replica_enable":             "90e8d66dd522e9e4e4535e6810d1feb4363bec862d3415ff748c8e3a0e5772b1",
	"replica_failover_complete":  "7411f8fed2d814c775de324d2da47a86fc916bc8523af5a85ac02e3de8cd8cd5",
	"replica_failover_planned":   "aea2d8840b8c048831e1ff351b56639fff12bccfe930aa51cb5e728b2e733c13",
	"replica_failover_rollback":  "f4a146d31573c9fa1dbb42f8765c0562b82576f869400ff39f92d914c4b6aa5e",
	"replica_failover_test":      "2140c385f62d382e7385cffbb79dc32dfa4450a8f0c16d8ba47e45017af050b7",
	"replica_failover_unplanned": "6e0c026bac4ff705aed60199c01fc0e13c1c6d169278da9e1b1d058f71bf3b68",
	"replica_recovery_points":    "0171dccf7c639db3881fd7fcfbda2fbbd0ed13adef524c54758c185165790e9a",
	"replica_remove":             "bb59812b05a11160e4607d4ecfa28f311652dc5fac293b7a910aded88c245756",
	"replica_resume":             "ff32549aaf4faac43cbfb12e7102d4dd6b573d8ec6b1bed9ff1577270a43f624",
	"replica_resync":             "1695595ce9d5f9fb972b7d0c065b195d59b7bea1377858e74ee04063342938ac",
	"replica_reverse":            "48d6aaf28758b18e6f2eae17e2e480ed8663337301bd651592f63765c9fa7a19",
	"replica_status":             "9c2341b89175da2d103250f5bbd0a2b9a5a348e50c05bbf880dac4ac8ae08d1e",
	"replica_suspend":            "e5af0145af39ba1cbeeda9fd165351e372537b460cafc1349043efec99939597",
}
