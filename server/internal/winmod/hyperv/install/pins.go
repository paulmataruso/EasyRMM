package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "0b650f0db8abce2f90018a0c99fedc0caccad853934459b3cbf981dc1d171221",
	"vm_agent_install_start":   "6aa6fa680472aa44d98436691ecbdd74abf692f2de4bd2997dee6ceaceea911c",
	"vm_agent_install_status":  "ea39529069307ec8938436a4501a67a3072e102fcfbab030d9d7d8ba118c6064",
	"vm_agent_preflight":       "32d4eafb1113a8e975cc78516122b8e3e93d230001e647213fc529dace2abe3b",
	"vm_agent_probe":           "f98fcd6a63dae0dd6872dd171cedbc3110fbb05bb64d812b0f26b0b2f65bd4df",
}
