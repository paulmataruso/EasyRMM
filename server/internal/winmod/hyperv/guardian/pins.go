package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "7fbc8d4971319f973a79fd489890aa9e41398b517b92d2d45f0fd7279c62f25e",
	"host_guardians":         "f397ae6213e6ea32046d92cc9eccafa41f86c8b86e1469dde19080f7c8b56f6f",
	"vm_tpm_grant_host":      "ef8a162fa785751fd8789c3f7ebff8bb340bb60c0b2cc80d7380a2d8d8f361ac",
	"vm_tpm_status":          "787ebe9db4c085693a039d37dee592ffa9e56dea3d1460661e17a8c17f0f5f6f",
}
