package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "7a7edd1a4d25492adf71b8bd7ef856a06f771310f592b5cc034df53a7ed7f895",
	"vm_pause":    "a847f5f3427cd7a1f026ae61ce3b216a60390a9e8cf7c46a936d928d88c60294",
	"vm_reset":    "28d987eee160b79b3373df7781a1d7b797bd1e37dc34ae7a01437e386a0fa0d4",
	"vm_restart":  "b2783dfebe166b16218a713e88417c6797e0a4836b09efe2b1a320d63538a5e5",
	"vm_resume":   "e37666cc66e17dedcad192118d55b8460163d7f87990227c66bd0f9e7cf64ae8",
	"vm_save":     "2fa1f9a9c2566b6c8fde853f8914bcd2149152cbda42af66103f7a7831c916b7",
	"vm_shutdown": "afe43b38f4ca6b652dbb1aa65eb77f049dc1692965b38e2b934f236776bf7e8c",
	"vm_start":    "1224110d635ec6958662d8c57e4ac76106cf9977cccfe26f47ef062026b11130",
	"vm_turn_off": "a8d15508e8221b1e4cbe0546958ad10a79337ebe98d4ebd63d769e0272e92b85",
}
