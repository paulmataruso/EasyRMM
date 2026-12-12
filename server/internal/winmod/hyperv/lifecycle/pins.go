package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "4eceec82a6f494f2fef1fc16d8d11c6b80c278a0254c02db03c737298cd84abb",
	"vm_pause":    "d1d4c359cc1cb2c340161e03e52ce563e59dfb155280f687bc482b8279db314c",
	"vm_reset":    "03d3b67d5db12f4e4d7b016b0fb27eebddad566507e54020fac3bf2c50cd4e9d",
	"vm_restart":  "6a27346462b5c68b8bfd273b5039c4fe63eb1efa4fd963104242ec834c378f8b",
	"vm_resume":   "7f120dd88a66f7b11ad2b4761f6d0e71709ec23c7c3274b8526a0a617f8504dd",
	"vm_save":     "f50a7b4d369aed44644928e6bcc982be03cb5797f2737a46daa1598a0c2a9548",
	"vm_shutdown": "8aa604fdaeb7f8a96df61239dddcdc316cd707a609e54f3697443bbfec5a857f",
	"vm_start":    "94d75def8739f00eb476e3e2c043ee01703033b4c356da0d9f8aabcc9133b238",
	"vm_turn_off": "edc1699b474ea14b5562d81f515f828e6e911186c70b183a110b17a34f3c5ff6",
}
