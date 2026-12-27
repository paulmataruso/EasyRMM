package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "769f0dd7e2db320eb50a826407e6e4add67db2f7fb6670916b7e9c0a5a50738f",
	"vm_agent_install_start":   "65cfdb5c2e770a001fa22e42566ab1b2f8217d36acf70fa88b6b045db57fe1dc",
	"vm_agent_install_status":  "8c8698f7126e44316d0c8ca8656d28c2df7a52e2b4ab963ca90883f42a461f40",
	"vm_agent_preflight":       "c6b5f329e1a9b301ec122dc6ee9b8012842273a0ebafec94087c11befb1dcc4b",
	"vm_agent_probe":           "c1ac00edb76efadb14acfef6741d40f9d5c35d5d04eb7ae30d17245330331162",
}
