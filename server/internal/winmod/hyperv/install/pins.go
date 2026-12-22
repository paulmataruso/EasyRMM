package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "302e9a695fee2edb620275da8abfc3810e6782e6e2ac793e4cceb7f0a3000f14",
	"vm_agent_install_start":   "19b416ea1c3acf39f596419660ba32a52cf397b80a534b037e763b8f33e25dcf",
	"vm_agent_install_status":  "c4db193dfb1c1d6d41bf3fd88c3c34c2672562bf6780575693eff6ea4509fc60",
	"vm_agent_preflight":       "c99f02770e33addb7ca75ebd5b7c255360dc017d6610b427c488e09ef168bd66",
	"vm_agent_probe":           "9322326a310dd0c0986bff6d36511b96bfe03527ce637cb92e3bb7d6ce77cdb4",
}
