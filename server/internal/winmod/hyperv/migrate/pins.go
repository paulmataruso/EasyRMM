package migrate

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_migrate":         "03277838259b46986bd677d4b067187f4d82e119187afcfca91a1b0752a46999",
	"vm_migrate_check":   "71e746b616c01f9840971928dfc40f829f9cb7db0b8df1fd1792637df28cf5e0",
	"vm_migrate_receive": "1d183bb9070bb9a736ca0169ca1fdd0d9f5417d1e664bdc90f777cfdfccebdef",
}
