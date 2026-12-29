package migrate

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_migrate":         "ca8614a63605009b387f3abe1c5614936f566b2f945a04e70d51dcee58cb1175",
	"vm_migrate_check":   "4f03186551df34df4cce83951c7013a9c6f752fae9d30bd5aea7795bc867a9ad",
	"vm_migrate_receive": "eb4d53e3ed90c2d2b3a9eca05bfa1e006f33de96d565e48382141ebd96de285b",
}
