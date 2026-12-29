package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "531b4ba428a70b8224fa0c63feaddff3859b460153b2124bf497fc368cbb9ff6",
	"vm_agent_install_start":   "07235943a56d7af0d06f4ff69f9f4ee8f4eaf39f1d9c9ab36f3e3e56fcf9b021",
	"vm_agent_install_status":  "910cd01b36ff06f49308d7f29bced4ce68358a4e0d1173290ec655edad42f951",
	"vm_agent_preflight":       "0055078ee921ec386c783e889bed9b9ea1564280af120896c43dc532d8dd4076",
	"vm_agent_probe":           "875036300d4a67c093c146c2353fda7ee8ade336266f6e647cc124e7e7421eb3",
}
