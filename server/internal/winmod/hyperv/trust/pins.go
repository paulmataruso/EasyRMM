package trust

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_trust_grant":    "dcee874747de097aec3bd48e71680e52c73d5b4fd2b7c74c6afa47e57d7ec9de",
	"host_trust_revoke":   "71d145e0c1031339e5d95250145b918283690cb10bad85c72eceee7024831be5",
	"host_trust_status":   "42a4d37bcbf4c3313648f7900a465a7cb4e1f6c14f662d3376c8c749f828578a",
	"migration_configure": "ae78e871e6e5a96552a2affc9b4a925601f445eab0be476297d081fc38c59edf",
}
