package trust

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_trust_grant":    "329c07e3ed8d4eb94fc810acf3055de1bf6f887aa9ba8af51474769af900caaf",
	"host_trust_revoke":   "001a45b44970544e96ec2d775c149cea9b650c40ff792a4108da64f3d5f6bf49",
	"host_trust_status":   "fc9a34dee7232b7267880618ac3ee8e37e18d65d824bc803db96b2df40b8660b",
	"migration_configure": "ab43515954d6db23312769ac503856ddf8a4da107c91c6e3308b3d0de0f1186e",
}
