package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "9340b39e08fae94bcabaa57c7e09bab4d98928f35d6b69e9b0c7656159e9a3ce",
	"vm_pause":    "9ca3f2ce46f2812f26bb5fd818c46e383d3f816919a6edf1c18642a3b8ba50a5",
	"vm_reset":    "5c8ad853e814fa7511a296de1f9b4ec97d1570dc1d52cfb9865945d71bdc1049",
	"vm_restart":  "a1946badc02fc7279d3bc07c9519f3fce1c3da5f9b24f5a25aa793dbc95d270e",
	"vm_resume":   "52ef5d97201a0ab34ec720bae5535c9ded5ed66d34a00ef4863c8266545070d7",
	"vm_save":     "1d80f66b27b9a4e5b84fc61d501aacf36aba340a4e8ceb2b9f8675d72cb0fe97",
	"vm_shutdown": "0de1b60e1b4f7217895a5a32aebd1149d34fcd45334a3c96795f79cc1f5a143d",
	"vm_start":    "dea6b1349637b01e2661e19a801545ebe806be879c1c54c52906b865b2d247c6",
	"vm_turn_off": "a40e690f16ff118fd40d2ca258577d472d85687f898e897c5ca52cf62663c071",
}
