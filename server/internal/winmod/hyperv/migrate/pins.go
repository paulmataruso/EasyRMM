package migrate

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_migrate":         "a0d1d398a762caa82be263da88b9bbffaf498952ad6d804acea4432385c81e63",
	"vm_migrate_check":   "ada564b01a8bb4efa696c18a42176fe82e524b5236981361f1673826103e0ccd",
	"vm_migrate_receive": "8e41289a022fd099a7f3b5125812a844b82fb47336a34e3cccaa5ce9adc39a80",
}
