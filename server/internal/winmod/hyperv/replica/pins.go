package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "6df3a8a7f25222ddf66147400bb7dc6c6582afec074db246988013fd4e822012",
	"replica_enable":             "329099f059da63413b8298ee95109aa0270ef410ddc47162a24e0982fa990607",
	"replica_failover_complete":  "fe2b95fde9ac9eeedc84d631b4935669afb72106e97345ff9ac95ae974f2a725",
	"replica_failover_planned":   "20628165005c6d23ef09ed17e957a87928a1eafd960e234198951056775410ca",
	"replica_failover_rollback":  "1c8286738229665f0206d3ab1f43dbb5c57721d067a036decb14ee5f349231a4",
	"replica_failover_test":      "33efc320ae023ae15dd5984aac4d94b567fda7330028f32e990a3d1c4d1a717f",
	"replica_failover_unplanned": "00fea5d7b77661f9937fe790d3e130dca1f147ad61f0cbb210addf501455e0e6",
	"replica_recovery_points":    "8654141cfc1f0e3ba8fd70964433393bfc5671fabb5721306618fbd4dc90ae4b",
	"replica_remove":             "eb6bbc1f7eea1f8500f04a96d159921b4a34226a96108ea73ab4416526e8ab57",
	"replica_resume":             "e1bd84713a8cc5b19eae21bfcfbdef704c1ede7ebb2c17eebc14d0fcd3ada811",
	"replica_resync":             "d57abf524dfebaa9fc9a9e623538d9d3c40418db89a1fc281938d19f75187e96",
	"replica_reverse":            "12899ed7b92107d589ac22ec0fb75208ffcb7cfcb60e4f73f8fc80f2110fef90",
	"replica_status":             "69056b7bbea85720b7c31f76f8a0e83f539858141828eb34111678b4cc0c89d9",
	"replica_suspend":            "d5cb47f454aeb2f9d0fed4869041c10c04fe09d3276f2ded7e21c5d1dffa4e38",
}
