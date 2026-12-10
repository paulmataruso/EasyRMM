package cabackup

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"backup":            "02e14921a3540e6baccfc21c1ccd682e2fafb05c2d3d47ab0ceaae97e206dddd",
	"backup_verify":     "0c293accd602e84489a499ef12a03fb4612fe85403d05b9e343c13f0e457b4f2",
	"backup_verify_key": "de6577e6fc4e25a044744b2283add5c239a10a4db8cf9129ace74ae3fdea2f6f",
	"restore":           "56dad65293879bd5f1563e297549bea12d9fa4f7273582700eb1ca48f056d7bf",
	"restore_status":    "368b7f9ee3f9c76c2eef43e2ad478fd017d87eaec9d9424a68ea9d34701617ee",
}
