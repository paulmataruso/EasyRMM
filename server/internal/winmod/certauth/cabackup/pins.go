package cabackup

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"backup":            "569cad496db29496377cb35fe7507d5ebb6e717df57b89f55d33d37185888d08",
	"backup_verify":     "8a061e669a25d3c4de2c5590765a461403ccf07896fba5026183cbca0437b9de",
	"backup_verify_key": "e4207914d11a12463975ad1cc804a6b3c2653450d43a1a0d93b048f26021c567",
	"restore":           "64933d3945ca1f6a66bcd7f77b8db7fad2682b44b84d68903ef15c76b984aa1f",
	"restore_status":    "39379b265b02d0464406f1bfe75285563b0a15d8be1d5e1afc2db149d3d6a2b4",
}
