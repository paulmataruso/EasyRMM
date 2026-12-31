package trust

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_trust_grant":    "6c09a5bf463b1ccdb1954b24f7a7e9fa6263ee8fa84a2f420848366fd2c849fe",
	"host_trust_revoke":   "77b7134470100952e2b187b4d278ca038d8e6b8a4db6f37173b1c4579713419f",
	"host_trust_status":   "a23cc27697bbcae366af78b955c3ff8f27da040a7406c64d4c730ead1a0993a7",
	"migration_configure": "1cc3b7a24c8a2507d4d556a1a6b9f4cd19c1ced9cbd52b54f54052a8dcf18dae",
}
