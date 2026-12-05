package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "3969fefab2918479333a815043f1eb3eb432c71a29e7325234172784cce383b5",
	"vm_pause":    "08390f4f3e0442ee4a11d0afbda7ef962c01cb4f339a1825a99533672e7d701d",
	"vm_reset":    "4beb936fb9848a64aef37017f92bd77ffa659e6d8dedfafa3d924d504a14ff9b",
	"vm_restart":  "79cc10c96d17ebcf50c3c5ad2338084490fe6272eea6789b14581ea2eb051731",
	"vm_resume":   "e3b3a44a7cd2778d5e61b4abc5bc5bb027f8099bdc4680e5e0a383c7f5343142",
	"vm_save":     "d929ecc640c4a3e3cfb2647be7c4b3c4200d49597f0a7a740740d83ce70e52d4",
	"vm_shutdown": "ea77c1ca53141ee85864e84c1ad71eaf827cda68c423b349d42d685c24ccaa3f",
	"vm_start":    "5ba18f0d8591b5ba3b0f74a6361929dac0237b135fc93f28400d5e62dcd2d6d7",
	"vm_turn_off": "821b33e556294d43205501fdc6a15be56803a5f42c37e861d004a0b2f3861c33",
}
