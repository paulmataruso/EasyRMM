package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "0c650ff4c3f9529344564e27becc37bcad285fa28f96ce421ad0869840118a2f",
	"vm_agent_install_start":   "bd732d011c8ae3325e38e11213b156ec642ea3f815e94487947bb4159eca5a47",
	"vm_agent_install_status":  "878080427808d143f08757148240417b3d037864f61868341a1595de4b3b34ba",
	"vm_agent_preflight":       "b4729f7eec69d1fcbfecc78e6452339f8e3d7b0e8234b7238ef65e84af51ccb8",
	"vm_agent_probe":           "055ac8b5408c864498cc705901f523698682d23b58a8e138d20ab212b1382d8c",
}
