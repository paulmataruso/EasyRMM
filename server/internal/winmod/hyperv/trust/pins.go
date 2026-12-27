package trust

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_trust_grant":    "38e1056426f1844a078891333051ce3dfada787dc3fe857fd8833bc2611a782d",
	"host_trust_revoke":   "503bd609e9936050b49e6930c380358b337acd45460f6085ac108ba315676176",
	"host_trust_status":   "10cb2f8126fad77a1a2269ecc5685f491d3845442f4efee9a7db0e0ecc8afa4a",
	"migration_configure": "aee4aa69ce8713aaa01eafd3cf0f173083bca87652017aa06f2326af2630c968",
}
