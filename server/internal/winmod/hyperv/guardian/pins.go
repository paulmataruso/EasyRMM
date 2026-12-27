package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "0ef3fed823ec9c84bb0320c0a980ed155f560f44b592e10acc4f650adbf84c11",
	"guardian_import":        "d5e00f5d64236ee3f9c745348d0243b31783cae1d5d2074f5df900a4f7bd4f36",
	"guardian_receive":       "d6b79dd3b9ff907c3349a9dc173d7f6cc800650912ea57c01cbc420210f174ca",
	"guardian_remove":        "a87782338fabd355e82f7e216a4fb1d1270f78eb1a268d313086e6ad4aa08647",
	"guardian_send":          "2357f050b8831473859371af6fb9b1bff311066fc8b2ebc633053a12a82df652",
	"host_guardians":         "cab4766890351b0e87fdcfd486208459a5c01eab028fe79afa1c370a424cd90f",
	"vm_tpm_grant_host":      "a80b072940b6a45a7802aded1776861d069827806bd2da6199b33a64844bbacf",
	"vm_tpm_status":          "1e65c91e98c4bd32693a83f7b106d2115cd3d3359a0596bc4cd204339618c02e",
}
