package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "b81127c2e674eb952ff9e7840f37fbd4c919b53925ebef5e495662d1e48e6aac",
	"vm_agent_install_start":   "01a1d7b688b88e2d3081603024e249fc0fdbae2c640bf09aa19c5c13459be51b",
	"vm_agent_install_status":  "0bbc90959b523f24caa6bd850a5d4c8c99c931c2c815a877a2548aa61c30363d",
	"vm_agent_preflight":       "3abf39d0774005ad1baa627f30d0e0412432be4f91cea997dfabea5ca5fa8550",
	"vm_agent_probe":           "b6118a81ab44b6fddf098ddc0a7efdf75ce37641516460e8f157998e4892c131",
}
