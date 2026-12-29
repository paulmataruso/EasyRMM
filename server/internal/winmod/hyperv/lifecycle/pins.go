package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":          "014e2d06dc5f456a1b614cdd358d6b13f3d9964766b64d29670501d5f3b7c26e",
	"vm_pause":           "27582349954ce79a7b1b9dee7a1acbd23ad6e0b1297ffea59a8e4bca44b2f5cb",
	"vm_remove_old_copy": "1ddb41cd2f6a931942360c830c2c6bec3f55df9df334fe0dbab0501e937ea368",
	"vm_reset":           "0c804c6d5fcb74bccd28ab047afd8c529451060e08fd57a6e606e91c36878ddd",
	"vm_restart":         "4343b201ad6dd1030f6c46d1c9aae23e80f19065f46ea9f1f6d1ff7b764f1bfc",
	"vm_resume":          "aa25be675f80a89937fd0adf1ad50afbb466a9ca22d38807c3a0c51d978ad747",
	"vm_save":            "3bd4894f92c5ece7650bc5ef56112641d4a91160e4452451e725df0a59d36164",
	"vm_shutdown":        "4c39260a98b01364971fa7c1049c18b3ad3aee6bc76bbb06434d29728ea3fbf0",
	"vm_start":           "b65db6f6e70c241deef229978709e2c37c7d3a5cec72e9f97d20e13ab6994b0e",
	"vm_turn_off":        "a714d1481e71889d8364958ebac675fee26db047c2194d68bb840cefd2559776",
}
