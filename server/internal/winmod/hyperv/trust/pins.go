package trust

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_trust_grant":    "84678ea9584ba91e27cde33e4c8b8284f585ded66e8b9bb78a6300a7a2031309",
	"host_trust_revoke":   "1bda14662e2c606a0f7b53c4b7ea9b54a8e3bcafa7254f1d293b0dd56eef67d5",
	"host_trust_status":   "aa35691a2c661b7cf7d56ef9aad122151b2075aba2278f282b9269438af21526",
	"migration_configure": "ebfbae6f59d38f7074048c6a841ffdfde5589837535d893ffc19beffb40ee54c",
}
