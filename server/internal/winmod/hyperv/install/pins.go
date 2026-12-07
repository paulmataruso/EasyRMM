package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "b8b7ee886223244b253d4939b1f64fb3240ea4517a361883bc180ae80060139e",
	"vm_agent_install_start":   "72e681c4b7b6462e1b9da7487bb22760d75889e3b550f39b86ba8a5a1887eb05",
	"vm_agent_install_status":  "5df63b3a01dad8c3974cef4a08a62a2c553bb6e0711a38dd14fcd17c001f8e8f",
	"vm_agent_preflight":       "8e07299de410d4a78210b08477080577a1426462013b1869f1726c13dfc6aede",
	"vm_agent_probe":           "b701445db4c290e90ae3ebc4a62450bf9397c5b22e996cc8112279ce58ace12e",
}
