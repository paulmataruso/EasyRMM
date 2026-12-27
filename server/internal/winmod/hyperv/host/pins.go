package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "f15592d256618a7db1acf0c9ee4c28c97c24784b81c937432a1a768ebe9f1830",
	"host_set":        "d6b4f0675c34ee8776b4a1e79ad175a837af3e48e016a427c6c3eb3406ad71d9",
	"service_restart": "f06ed75e7d24436625d33b6a570b49420c6e923f0a05fae316dee42dd9d1abcd",
}
