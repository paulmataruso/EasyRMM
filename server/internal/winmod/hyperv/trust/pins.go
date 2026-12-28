package trust

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_trust_grant":    "ba9dd8929e23eb4d518dedcd99b7a7862be1bc71b73a52776c48a7b9c8765365",
	"host_trust_revoke":   "1c2318c99a3d80671e8e05cd209eb9cee7585bade692a3a87bb22fbddb4fff40",
	"host_trust_status":   "fa51e64a39507b8fba1257283cd0298cd3474c433be25044ac2ac092636fcd95",
	"migration_configure": "4d05bd0e285a63992b48786eda6ea4b1a84f8f79a12d55657153019bd51c020b",
}
