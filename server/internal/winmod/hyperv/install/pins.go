package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "56cb9d99d01386565ba91c400fc681d435f575997c22633f95b9d5c59b04c50c",
	"vm_agent_install_start":   "68340a28c8ca3309b1a54348f4a7a6b8b65f42caeefe683f6de247c4bb6e39a7",
	"vm_agent_install_status":  "510f528c2c9dabd1850db05ff44594d53a38769bcf58877772f86c8d978b9ed0",
	"vm_agent_preflight":       "388b75dbdb05d658775534befce9a806f7697669d05e99d49d1265e40d875097",
	"vm_agent_probe":           "27d2dadd3a427dfd482302b1e3bc26a4af77ed58eb92704fe3bf7f9a5c9e8eda",
}
