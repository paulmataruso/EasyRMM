package cabackup

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"backup":            "9a33d489b3034f0ff437e9cb01e18614afb97b9d6a53dd582c28604448f014f9",
	"backup_verify":     "ae80f7d0941d1179ae68cf3983df92f0e06aa8ece496fb67b46eb5b7e8a63129",
	"backup_verify_key": "38709ac6bafe98c837c13f93e35489396081ebfd6af6525801c217f57f923478",
	"restore":           "be5d670237da6a2e71c86d437d5454e1df5fa02b2a4b0322c95c3d84cf599110",
	"restore_status":    "8b540b2e85037845d76d0331c4575e7a8a2acee41d42a92c8a61ec22a012e79d",
}
