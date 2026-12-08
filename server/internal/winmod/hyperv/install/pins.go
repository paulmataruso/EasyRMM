package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "1040951c06213c474543920fd02150595483921a5f3f49683a051cc1c8e5951b",
	"vm_agent_install_start":   "c340d5743bfc4f7314543734ae5d58e6736dec60f8ac4f0610a042b714087957",
	"vm_agent_install_status":  "51d68179bfa5982fbca9cdf94816dc71141df20d2cb9e15b70196e62cae79e68",
	"vm_agent_preflight":       "88f37843756bd2f7fde7ec326afa301847ff60a64cb9307ed1c3cd7f6531b42e",
	"vm_agent_probe":           "1f33391e3597221e1c57929ca95358b9fff772d1b9c4aa1d09ce9dfd1c2f3667",
}
