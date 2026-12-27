package migrate

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_migrate":         "7fad3e4aecf3f487247210d49298e519e4aedfd65d139fb3cc350d6cead30cb5",
	"vm_migrate_check":   "ada564b01a8bb4efa696c18a42176fe82e524b5236981361f1673826103e0ccd",
	"vm_migrate_receive": "f8ac90da3f5a6b4d4ed856ac717d3dfc1b41db66556a00f219a268e052b439fe",
}
