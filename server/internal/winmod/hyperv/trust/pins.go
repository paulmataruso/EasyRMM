package trust

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_trust_grant":    "185f2467e48e135cfb7677a38c84fe8ae5a821b5700ab61ba055769dc3cdc65b",
	"host_trust_revoke":   "c41db63ec6f7849a0454b8b43e96bcdbd054930b0863c3b8f7994109aa5aafb2",
	"host_trust_status":   "027d61e830037ab86dfdd34a51d4913fe860b4077b8537bcc34aace87350afad",
	"migration_configure": "3516880cc71f2b94be1c7662a5b19bb5c44ca9038a4fca8b8a07863dae8f59d1",
}
