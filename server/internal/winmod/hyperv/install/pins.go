package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "cd0d7d1a06105967a6cf59ba17fce5ede93587b28448c60c5a0d11bbdfcd5292",
	"vm_agent_install_start":   "58372314bf8afa0107b39a66a09022c9f5be4a5f3a3b03e8dd659722ccc1a4f9",
	"vm_agent_install_status":  "3d2d202b355d3fa00fe20fc4094fdbfc6c66576e1a7edf597873018ebf5b8539",
	"vm_agent_preflight":       "649c0b61db2ca3f1b3579a0118b3ec8f2c541a94699009e95c70a95c2c0d2269",
	"vm_agent_probe":           "5f9eced10dc70dcdd13d1928a689d8c41a06cfed969fd3163a7b07c90f7f6a64",
}
