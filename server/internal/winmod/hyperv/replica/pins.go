package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "2036780029e8568fdcffd3ba65996d7526eebfc14c2f680ef781f173a189460c",
	"replica_enable":           "1ecdcb2b2bd0ce315861893d83a4a5fedee76660a12fa111257c9b73b1828721",
	"replica_failover_planned": "2349bd6aaa14a6f524c86b72b6220bffdef99a025eeffdeaa936b3ec5c16fcc0",
	"replica_failover_test":    "85df88db0879e5a168bb7bd569b055d2d78fdd350e5ee9db2eefa23eafdf7521",
	"replica_recovery_points":  "9a0533a70f3103012b57b08b005311494b5bbed1883c9cf75e5b915a170bb1c8",
	"replica_remove":           "b71d787e3e202e054d5c2d6f86992789c439c86436c2b9689e445b7100c15d50",
	"replica_resume":           "8814ec8f988540264574271c669cd993ff254f3d87e99336ec361c222ad21e10",
	"replica_resync":           "40ad2959add98a394f5caa640fae298da35b6aa53a79e8d410b7cff27fc553ac",
	"replica_reverse":          "213c66f31f8cf0688b6dc9de2ba1c3bb41a77d7f4c18a1286d83ab08efbdb0b0",
	"replica_status":           "b04f222f4d37710380e23c3500f4c64eb39b8e9e5d571d3df8f193ae75a2d853",
	"replica_suspend":          "3038bc31f4fd8ca2e556e71b56da2ef4ebef9c5e98f0c7dd60ad37a5bcc06808",
}
