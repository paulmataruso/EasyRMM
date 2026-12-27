package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "4fc902661fd8e09d5a4d22f9891d39904043723717ba85a4add60619cc621217",
	"vm_agent_install_start":   "09bb070d56fbba0b617edc35e877bc9d8567cb3f83227c0447e00a728e506758",
	"vm_agent_install_status":  "601aba03a3f2e89007ae93342ef8090faaa1146936c2a5e127a51f904cfa632b",
	"vm_agent_preflight":       "d5e5d5036673c5a8135f412ead2a25a8486329120e21efe37baf34a4f259a7d5",
	"vm_agent_probe":           "46d3950b123d954d839ada945ce0d08feaf5fbee7ea25c652983c12e01ad8223",
}
