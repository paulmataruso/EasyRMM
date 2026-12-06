package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "59bb6a45f679cc1c3d8476291bc9f568dec5064e8afb237d3f6c86ff8cc6b439",
	"vm_pause":    "e0c5b23efe184ccbc7be5b209e12a80183e13b3a1906870ad9cb324d6de9585c",
	"vm_reset":    "e4934b57a2c3173a7dcc9cd7a90370f3438b37d37638987f41340a51e56816b6",
	"vm_restart":  "69b59634be9558198e573464e13d113ca63e3e3fa93d444995ba3c039c92351e",
	"vm_resume":   "57175b464f4e19e466200e067a255dbb40712c4e2aad02f00f45df3f04547d27",
	"vm_save":     "4c62ded32e1b4bad5a5596ad8d79b3226b6f8b657ceee7a6fd82f782838f6f05",
	"vm_shutdown": "837b4f782acaf7f5412ed92b757e09e0fe517c83719e1178357bab41ad32fce8",
	"vm_start":    "08628a3fdff751006f6e042f233e5dd9ca302e2549d7d17fc4513c9434c17f59",
	"vm_turn_off": "df5a4fa04d379143e597269d7efe910111eb6fb0642ee5d09228e3cb1cd7d297",
}
