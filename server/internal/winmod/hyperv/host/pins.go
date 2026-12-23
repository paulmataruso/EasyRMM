package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "aa9d5808471dc27415a5431c91eefeae05ece91475e75d39c730e4c3126fa080",
	"host_set":        "9aa08dd3156f86b7329c1b18430afa66b8cc2448bc8416dbcab82a2d13a30237",
	"service_restart": "32c98751534a87ec89f0032f636e12ed1d4b7b63e99b9dc1e9144113ee192c1c",
}
