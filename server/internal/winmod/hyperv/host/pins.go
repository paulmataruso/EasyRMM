package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "a762f01ff2891b6f5d847b34736803a74290eec02055f4e12ac7a18d19fff0d8",
	"host_set":        "cdbf2721788ff58b0bd29c0626c5a0a39a60a1d3c983ffa64978a3c302811247",
	"service_restart": "1bb7e48645f7690573f10b05cd9843e84a4ad1662d7246f932d91d5d026ddcf3",
}
