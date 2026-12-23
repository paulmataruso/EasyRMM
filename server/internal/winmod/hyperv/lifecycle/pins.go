package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "1745bde7a4856c2cb51a91e1c48225e5046085c73dd8631abfc65ad288a470bd",
	"vm_pause":    "a2f7ebf6c2542979f406fd531c617c363c02c43621a195f44bac54d0f78c6b93",
	"vm_reset":    "42303710dc44f4128c363f2d6258b40eba4829ac55eb118ed72870d2f2479b2f",
	"vm_restart":  "6bcfd2bf5bf0f0c9abe973ee3b2fa96846de70d4da6b8fe8a236dad43e3753dc",
	"vm_resume":   "c5c48f0fde8341213306f593d25201d9fddee7c018fb01d27253a5c9fd473e22",
	"vm_save":     "c82c61eb0db8a7e35a143025d510e3fc70431dda7ccfb49f93e4fc38e2b4c479",
	"vm_shutdown": "6ea93a754c7d05961d9989918b6fdbdc66eaf93463f24aed7c1d7b3d5796bd11",
	"vm_start":    "24e17ca47e3a7bd06e0b2cacbce4eabefce6f12174f89ed8d673accc9ba99f2b",
	"vm_turn_off": "4541059e22b12d6eba643d904755befa7c8087f8a59117ce634e3e116941618a",
}
