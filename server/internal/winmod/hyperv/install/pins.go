package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "d025153e09cf67349b8e0634f74aa6fe7ac0a8a4542e215b5377cdefc3d784e9",
	"vm_agent_install_start":   "8816fd76e4ab24bcf34a02d08c04c7df7838ea49a47660f6356c26386fde4bb5",
	"vm_agent_install_status":  "7749752bdf83c880dc1679e61b0bf73cc8638861d0c91c750587459703c7049e",
	"vm_agent_preflight":       "cf2731194cf8aed41a880def358436d3a5aa11caa0a748b53eb7f977521cd965",
	"vm_agent_probe":           "68aa65b74af02384030ef34b754d3c6e0519a4aef94bd1b335ce217449fe1c5f",
}
