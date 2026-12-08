package access

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"console_info": "be81b4ea0a69f7549c588fc60e138563e96f02f4206197589361793f2971cb3c",
}
