package migrate

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_migrate":         "4f34ce5793d8c61b99b7c39caa575d495d13318e997903ae0193166ba7e26596",
	"vm_migrate_check":   "4f03186551df34df4cce83951c7013a9c6f752fae9d30bd5aea7795bc867a9ad",
	"vm_migrate_receive": "e5b44aa8a73fe860e2e43fb498d01226bd6ce25d8cd4b88a60a36ba1031bd77f",
}
