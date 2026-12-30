package migrate

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_migrate":         "519d46d48d82a7e02ba40ea6ca376a73cc60a1271c1451e2adc7b5b6a368c3c8",
	"vm_migrate_check":   "3dc6c01fae1385f4be3bbc25b1783343215ef69e419ef40b516cf4677ba9e6dc",
	"vm_migrate_receive": "197b233a28f1d5e9fe2aeae45f64cb06bb4c90bf71c3f66d4ce0add2bf316660",
}
