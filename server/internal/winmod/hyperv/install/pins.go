package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "e662fb6b074d48bcd5d004139af539214e22f4027460daa017f7131382131a83",
	"vm_agent_install_start":   "3690f3f334882e5e36962a352481ba860863e9e1c36838dff7072876f2340800",
	"vm_agent_install_status":  "9b71b14cfb00bcc87e22187be9ebdda7362401547c4a58a0b52c84015058f175",
	"vm_agent_preflight":       "ad9a64972a69c70daab12ca7bc5acc8278de719493eef3d3de6540e3e1fa4ae5",
	"vm_agent_probe":           "40ed1387a86eb96499680a5d8bca977bb2c072f328ab5ce5470006f34b09f454",
}
