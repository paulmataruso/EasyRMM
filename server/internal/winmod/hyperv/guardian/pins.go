package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "785d80c446c0b96b5f1555fcebbbac3f0176183269f6f2aebff5bd54e53acfe4",
	"guardian_import":        "1669448c5b0e8ad5b71b02b0324d6c2110a395d45ddadaae032152a91394f129",
	"guardian_receive":       "1d5196d8b54ba637596f319bca8786c7650ea1b5960684de150404ed5f4b9a5b",
	"guardian_remove":        "c4c41aa403e0b55588a345c647d55802a4dc24c4c02b45da746af527612b80a1",
	"guardian_send":          "9e3dc2ff6c5dcf7c0f00cc875bf31c4c4fee731f676d5225819bba711a1b46cd",
	"host_guardians":         "388656a9ba74e8bfd52739fdfd61f558d153c89ea687288e35f7cf6965be66de",
	"vm_tpm_grant_host":      "421739b2f3a9f2a1768e1ad388a63b9569904d4ddf6235e9165c9a52eb61f57c",
	"vm_tpm_status":          "4a646ba4b92e389b48ef07b7eadfdb9fa358637cc93057cdfa81c4f5a37f4e17",
}
