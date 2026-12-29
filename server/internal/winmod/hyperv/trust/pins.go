package trust

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_trust_grant":    "3874d60b6f3f66601632d122c209ae2ca9fa3386ceca61cf7755807e036106e0",
	"host_trust_revoke":   "142a7bd46c84caf4771f3ab5a17fe486e0f033bab28575063306fe84925399d8",
	"host_trust_status":   "c0c39611810eaa7fcf53fd1d25a69b8800c85a63c175c65ce2ac612b045576fb",
	"migration_configure": "df58ea1cda3aec6cbbbcbe5ffebd163c69835a2692c149dd42f689cac8899713",
}
