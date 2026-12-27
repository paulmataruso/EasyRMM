package trust

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_trust_grant":    "3302fd12ac77d43ea672e129e34a1e917174a8e37fb2297a56c8640152a66c4c",
	"host_trust_revoke":   "3d34dbd3440bab85d1d23139a56b36b2e51696f5090de08a0506e9afc2940494",
	"host_trust_status":   "5dd8883a63a314bd54dd560bdc26c39945d2b0687bc3f45ac94a86bae67cf709",
	"migration_configure": "febf4b323fc9f472d71f0244aa931b11d600882f249cd08f5e7b33033c4ac3fa",
}
