package migrate

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_migrate":         "1bd45d6186b6ebb80507c76c67fb0c7be1556583cb62e31efb271c16dcb40782",
	"vm_migrate_check":   "ffc1d69032e2eb5473318c67dd95cca0155afae8b8b128b140a6421b2dbb575c",
	"vm_migrate_receive": "dd74c876c46b7fda9daeaf19a118a7d1c016b454c2fef47136404add5df7e915",
}
