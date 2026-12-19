package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "9d34677739e1dd946380f60ba31ad888848f34746c1e2c1e3c45a5d6c8964119",
	"vm_pause":    "301c475820ed00d0dd8c9bc666b3f30131ec4fcf9d54aabef10d145393732c63",
	"vm_reset":    "8e1787146384d5a294fc2c44ff45bc9e83aa738786868e67034461ace7137e7d",
	"vm_restart":  "8e22c376f7143cbee9869b1ac22a5d8c07f57bbb3afbf4a61946f2944915b91b",
	"vm_resume":   "ca9e8894153bb2aade009e6fab56b24d25335f2d686391249668a29d2ce519ed",
	"vm_save":     "406e0b98d27cafacd448d7b5e26e775e77ff2999ba4cbf655933de41f142b700",
	"vm_shutdown": "af0f0dc7654fd7749697fec6fa599c09d9fde293e3afb7f59e4b9b953d7c1712",
	"vm_start":    "97b9cf3eee4a2b3fc3cb0ec2b27275c37857733a04b7e8a88a105c85b6b65102",
	"vm_turn_off": "f5c140ba6ecfe7f02754cca7fce75f790556bd397f5470bdba77ef1ad93c161d",
}
