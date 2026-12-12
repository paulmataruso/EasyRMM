package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "40ab37ae9ae5cdd178b5087733f151a19196eb6276eb93598e06925d2447f482",
	"vm_agent_install_start":   "9c048697de21478846a1c698b464101958824e2385d47130dfd3224f109c26e4",
	"vm_agent_install_status":  "d39b3e7b464baae418acc6eaefb1f62b206a0c84207fccbdcb707d35d967a7f9",
	"vm_agent_preflight":       "24b9e0f94bdd57f795fc6474a20ecd9b1ec1dd6e16be797f8c714c1a5e2becaf",
	"vm_agent_probe":           "81b1157ee410e9c97a927db74fb18a0b3f82f9ccd1ef0162063141cd3f0e49a8",
}
