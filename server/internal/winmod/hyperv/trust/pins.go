package trust

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_trust_grant":    "a8661c1dcd48555ffe46edd3ec783bd136433df871558fb50c95c7a2e0e08ac6",
	"host_trust_revoke":   "6c5e0c9f6db06152bb14f08e75dae72bb7a551585281c1fac6db00dfd292c951",
	"host_trust_status":   "972dbe39d5bf6140bf6aa953ca814ad3f607ea42248c81a07d09610cf01128af",
	"migration_configure": "99556c2a3568ebc41e8a6b538346cd9b05836593d67fd35c70d7a0c77d29687e",
}
