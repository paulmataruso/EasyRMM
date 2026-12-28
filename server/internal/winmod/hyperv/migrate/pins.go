package migrate

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_migrate":         "fbcddb9ae002fe01db2a0adedfbae7ea69397301b8d30393807bc01fc6a92f07",
	"vm_migrate_check":   "8332958814b1c8fe234aab4b32bc04be26e9f6f60b5de6d7a4b22584a044d685",
	"vm_migrate_receive": "70e70d1635d406ac0a2b427170cc85d69971a59c373da32065f209fddf9c6e51",
}
