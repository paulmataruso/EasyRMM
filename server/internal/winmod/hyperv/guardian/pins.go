package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "c70b387e4d81f60f131c12d962cb420a9e93c85117bbc351622ed5d573edeea9",
	"host_guardians":         "d6291b3455447cab60bf8607ad9e4e7df6025c4cfe494ddfffde5fa570f14c8f",
	"vm_tpm_grant_host":      "e37f983e83ae2d294e5b86c5783a9a6305fd40b1bc3e619b844ce1d94cfc57ae",
	"vm_tpm_status":          "d05883bb13cc8d24ad9abafd711e3f5c2808edbfe46d70821f617fc10f72adea",
}
