package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "afa3babf140b34b42ea1e65bfb951b944d3db43f77ff4ad9eca4726ad4beb6fa",
	"vm_pause":    "0fa39d01446b4cd95832564a450807d3e11b906463773ac98b032532fa2a2472",
	"vm_reset":    "5e81d43932eec30d44185fff0bd8f003a56f778cf72d3750882e45892077fe8c",
	"vm_restart":  "2d7386d9a79844f3696cb2ae5fb5b51869ed3f6402dc8dd9ce6c9217acb1a95f",
	"vm_resume":   "82c0958a4cd73463b95b60e661a049b68610090130c0b27b0fb6f7e68d5886a0",
	"vm_save":     "296626956ca28c1809f11b98ada39e42148e24b181d545f49b4fb29b55d69c95",
	"vm_shutdown": "c95fd1ab55dc6c3ea97ff90535d222483e6c8412e0eed708eda5c7cabdfb6973",
	"vm_start":    "90b2e1af6155eaeed4c9849281162e4223f04cef7fe399f80e451d888ab245e4",
	"vm_turn_off": "a45964ca0f3c00378892135016c2a5ded1c2498b49a7a408350bb41151878be7",
}
