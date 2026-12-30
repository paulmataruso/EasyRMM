package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":          "cc1f1e158dd84b52002e7fb33997d2a302356c687ddbfe4ae6103d534bf64c5e",
	"vm_pause":           "e795eff58115b27ca84430d2cb9e7efc2b5c65ccf0d719da7756d8ab26db324b",
	"vm_remove_old_copy": "4e274060d35a5ea557acf5e1bf38e8cdd5b60a808854353dc8fec8ad742ba62f",
	"vm_reset":           "e7e68ef9be0c04714f7f8fac4239e93f185ffd03a9c19c19c2fac7cc7263a6ba",
	"vm_restart":         "ad574f5aa5a4cd6d09189903faddae206f5ab3d1e683cdbeaef511c52999cff2",
	"vm_resume":          "8c1ad05c91e5caca4886e664b51115a8d17e389c757a8f39fc39d3a1e9d71b88",
	"vm_save":            "a344d5733e48cd85cd02dbe83dabee9a8d70150a0d6f50029e1e0bb84b07a34a",
	"vm_shutdown":        "f7fd5e71a45a3c87f0d840f347dbaf5f85e3ba0475eb6d906e8cdeb4aef985a7",
	"vm_start":           "63b4a9849859f94110f7291d8d17b97fd828a1d74302471171aaadf8489f95c2",
	"vm_turn_off":        "869e019d15054f10b4f8804fbecdffcc4b22c600e0fae117274675f8efa8c3c1",
}
