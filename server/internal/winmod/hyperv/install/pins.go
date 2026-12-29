package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "a344bc4225e948626d541a7774f05e047337b811300eede51b3bdb02117f8572",
	"vm_agent_install_start":   "905c605c79bf67e634b7ad5148dfe03ad5f09208001550822d56d6a62be3cb7f",
	"vm_agent_install_status":  "11b997ecb2d80b9ea2a432ca5046de799ecfd2ec7049ae89840bea404f170436",
	"vm_agent_preflight":       "76173136d9e8a2670031c287586b6281898e2e927c4d3c817061995657e8ad54",
	"vm_agent_probe":           "67c92ff2c0f5bd98378e08b0ba009dcda0830578550edb27e88d274ce36e2916",
}
