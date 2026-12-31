package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "6fc8d18d14c7d54df71d9b48b21018294225e44675ece875cfdf6796cd06bf69",
	"host_set":        "c6c14e1ad9ab26e272d41c4f6fa3125bd358d00e621f458bb673432883fc8f0e",
	"service_restart": "1ab355b7822c5ff080e40e326a545c7f62cf4edb60b3f6972595d82aac225161",
}
