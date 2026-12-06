package cabackup

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"backup":            "326a63222af2b68cb161962e065f0e3602896ff61da4384c7c947c4e52ad319d",
	"backup_verify":     "0e2a663c901797ed06cd5d537952d81a3e2799ff3e0e9ade5a9258e76d16d297",
	"backup_verify_key": "744c9994cbdda9143d498b025008851e1f22bb7c2de19d987ec9f9a74303c7d0",
	"restore":           "56dad65293879bd5f1563e297549bea12d9fa4f7273582700eb1ca48f056d7bf",
	"restore_status":    "368b7f9ee3f9c76c2eef43e2ad478fd017d87eaec9d9424a68ea9d34701617ee",
}
