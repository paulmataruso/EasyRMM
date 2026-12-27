package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "47ca4d9e726d5bcbd773c2bb95a14f960c692d31aef97885396bcd233fcec31f",
	"vm_agent_install_start":   "5bb2bbeebfd320b14259afd1a8a863e6a083c7e3d610b23298899fd4d849123b",
	"vm_agent_install_status":  "b57ed32ee797cc2de2562f55989549e75b5b1d055a2ff3fc40a825d7d76fa6e9",
	"vm_agent_preflight":       "e826d4ddf6352b47ff794ed34e712088b85930d682960ba937f46446705e77e7",
	"vm_agent_probe":           "e502c03ffff7ab77d0cad90b1a84e83aa187004d729086ee1bc4a958f40ab5bb",
}
