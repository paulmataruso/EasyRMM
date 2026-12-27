package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "e30fa79276a667be65887f96a285234238cd7f7f0942a773ea22823f9e848aee",
	"replica_enable":           "92da50a1120534274b4057167315f8f5e3fcd2692c5509586e0d4a01acd2989d",
	"replica_failover_planned": "689173b3c1f07755fd95a2315987eec0cfc47d9f364d19ac9d566f472bfc4ed2",
	"replica_failover_test":    "85df88db0879e5a168bb7bd569b055d2d78fdd350e5ee9db2eefa23eafdf7521",
	"replica_recovery_points":  "9a0533a70f3103012b57b08b005311494b5bbed1883c9cf75e5b915a170bb1c8",
	"replica_remove":           "b71d787e3e202e054d5c2d6f86992789c439c86436c2b9689e445b7100c15d50",
	"replica_resume":           "8814ec8f988540264574271c669cd993ff254f3d87e99336ec361c222ad21e10",
	"replica_resync":           "40ad2959add98a394f5caa640fae298da35b6aa53a79e8d410b7cff27fc553ac",
	"replica_reverse":          "06b88010e916cfb0b832ded100bb7fa0f911e1dba54c01bb1780bca213f339cf",
	"replica_status":           "b04f222f4d37710380e23c3500f4c64eb39b8e9e5d571d3df8f193ae75a2d853",
	"replica_suspend":          "3038bc31f4fd8ca2e556e71b56da2ef4ebef9c5e98f0c7dd60ad37a5bcc06808",
}
