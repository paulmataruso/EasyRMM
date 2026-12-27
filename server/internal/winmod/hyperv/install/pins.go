package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "58a6ab2c9a41ed2b0fe90d4aeec905da69fb85773f5234c36f9496779824a7fb",
	"vm_agent_install_start":   "8ae77379af345e7767f8ecc035d3ec420c715e8674c258817bd9986f8976ae6d",
	"vm_agent_install_status":  "355809d41b1fe20fe2e3ff185dbc41296ef47f668e6ee22b8bb9cde319c485d3",
	"vm_agent_preflight":       "8cd6b2aa3bba14c6e819bfe9bb6daff8c33aeb7cbcdccf8b22ecf3cc98d2ce05",
	"vm_agent_probe":           "cfa5828fe7af0a13a9c309f63c92f025a860cd5f8cc660b562b89d3f7533a591",
}
