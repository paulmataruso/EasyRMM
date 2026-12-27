package trust

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_trust_grant":    "0248f392da3a4f9c302740ab3412bbea97a90fc81d040bcaf7beb642629d9abf",
	"host_trust_revoke":   "bd3a8aa712d0b4c04322d1e7b576ca10b0c39a23404fb5dbd2444cd9193d0fb6",
	"host_trust_status":   "da42532e99e07f2ba3ef99b21591ecbbac284b4d546cfba70f1dc8246014e697",
	"migration_configure": "f44e57c20595c937df3fecf60f48e0bde93205b4d0906159e77f476e8afd138d",
}
