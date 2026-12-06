package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "f7740d1bd56751bce820f16e62190ef85896ab6ddb5d5ea3c7b625f0eafc6cff",
	"vm_pause":    "69daf7cb14435213a0d56e56532c5adeaa5868d86e63148666d6709b7eeb52a6",
	"vm_reset":    "39d54635db1f7352a1f268c53d0b9cbef9e09e47bcc35b92ff8ae65351a0da49",
	"vm_restart":  "4bcf8e493035c0e198304b79bd9a5c93847a38da236bdadb96d30de0ac32e872",
	"vm_resume":   "8bf0004ec6b8724ed8e2a924f454e03211ef373b3d3a45111b2afafc2a3e9c87",
	"vm_save":     "10f946e729e15dbe276d5f38a37076ca50d2b8ab432eb0d2b866d901542e06de",
	"vm_shutdown": "0bf44a2e75da509764bcb53e38a5b84e057b69e25b09f06256af489b0fe4ec0d",
	"vm_start":    "ac3de8c10554efe66e8bd51b4e37b5295d513922db26a05a774e6a090c7b2cf2",
	"vm_turn_off": "19371a496f77ebda4ffdda13b41c571c783745fbb2fb90a10206075b04cae4e7",
}
