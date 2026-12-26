package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "3b5be8f0691c938549f2855cbf20e759f03de8983ab5caf8744484f79a30cbe8",
	"host_guardians":         "c2790f3c3895a647948e98cb80d68a8205e8511f067d0b9b84e149d82a625d92",
	"vm_tpm_grant_host":      "6fdd7772a43b8d0b16e86809254efa3314bf43fe30584832eb37cccdfbb1e27f",
	"vm_tpm_status":          "a778db0a4106d4a5d744c4fdaebfefd99b5d0a06d2f6b968e304c7b11aa47ea0",
}
