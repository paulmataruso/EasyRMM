package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "6500011e3fdc0cfb7458e3037b0838bf541480ea1e84cfbc077febb84c22ee54",
	"vm_agent_install_start":   "9647091e695534a07f8e5892585b5d58affc9353b5bd4880ac2af0a8bd5f2528",
	"vm_agent_install_status":  "d471fc7db7d99f98a35ceb66b89ca99587579e4b174b82f4b4370817b6cc5824",
	"vm_agent_preflight":       "eebbde7865265f17853e958b21e9167d18e3a6a4362fbad08e4cd8acf03cb0b0",
	"vm_agent_probe":           "a7f45eaf2cfc6cfb3a82e4a10ad1768c3cc8fb896578010cad96a998e1fa8b3d",
}
