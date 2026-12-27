package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "be6c746423ad92d4ad01225c548266f715f562698e342cba8a595c1e5fdf353d",
	"replica_enable":             "57855c3e03bb7e449e941f470e8bfc1e7d0db1140c6eda5f7a5a3d0062dc91d1",
	"replica_failover_complete":  "0b0270e238365f62e6165e28d954c1d581d5d1da71ca3b6f19b153cfe901df9e",
	"replica_failover_planned":   "ff478dac3cf230a516b916852bf65d6312c855ef750f8e5d997ba73c6fd23e81",
	"replica_failover_rollback":  "006bf63a2f62db19cfd5671c2c90b1f81169e5c5133799ecbd7210291f5d872f",
	"replica_failover_test":      "494a14ae2f7d7ab2697bcf80009755b7947758f41d277195fd837dc45f26ea6b",
	"replica_failover_unplanned": "70f29e4099b4bcc4e7b293354dc07e5a1ff8573068d682f04b09f5be2f7ad5ca",
	"replica_recovery_points":    "e8194ee3995b00945242c56fc390e7eeb34f2e4a31482f1c714b834e8e56d4b6",
	"replica_remove":             "84b8330953a48ac92afef3d9f9fa352eddcf4814cde6a81964c51ec8249cfd4f",
	"replica_resume":             "5629860c12fab962cb1bf5b9479c71a4a76d22947337b1d245fd61196b26f804",
	"replica_resync":             "a70360828808753d54b691f4925dfccaff6adf76044f1863e648724da824386f",
	"replica_reverse":            "90125fe766058da0557ccf2926f52d3f43520a0c504b30c9dd404326bed5b0b9",
	"replica_status":             "20e331ad6560404edc4850eaee718608d56982122e52f7c4137186ab6225a664",
	"replica_suspend":            "323d98616d04ea169a68b9d54a3c0e1485055c938730eeaef4ca805d7f4ddea1",
}
