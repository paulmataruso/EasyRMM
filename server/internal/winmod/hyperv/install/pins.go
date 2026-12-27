package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "41775f94fa7c7d2ca41340a4a0325b77a29d30381e1ba965cead5728ae67a108",
	"vm_agent_install_start":   "75b3ef9303e60e0306b5b5201215967f4396284bdd06d551d961e71cc807ad88",
	"vm_agent_install_status":  "b7f055f2c6214dc119e44044aa5949e5d0fd403aadf2154a71ea1534924f10c9",
	"vm_agent_preflight":       "64e7cf9516ff51ebd997392e564384d5194b72b1c5da2ea3f6f5a138e9725c27",
	"vm_agent_probe":           "3bd198b51a102b3d6fdad29578d160a204cebd12c4830f2d99c472f64f219ce2",
}
