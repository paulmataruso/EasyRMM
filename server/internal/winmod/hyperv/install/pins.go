package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "baac9adfd3b60af2a44c4b23d06207b968aca63ee764f140cabcf0c827ae55f1",
	"vm_agent_install_start":   "69f7a3b75f5cf376fb3ac9006663887746131d54d5c0a3fba4566d508b80413e",
	"vm_agent_install_status":  "02d922509768867acc36c967c4e8733c059a79ffe7a666158513a5bf479d43dc",
	"vm_agent_preflight":       "2d3e3fb7a93d891329b2d7aaa04e34d6049d1e2fa0cb1aac588e78ab26dd10bf",
	"vm_agent_probe":           "41afb6010683c2f0169fcfe60e626990c4fca4e601ad33f83c913e8b8ed6c9a3",
}
