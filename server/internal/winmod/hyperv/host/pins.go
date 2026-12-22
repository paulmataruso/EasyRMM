package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "bcf66efc78e33fd865645fc746253b4e7911f64d7a1a6c6297999e435e65278a",
	"host_set":        "7efd6b5e10e4a8c31d1db3b7cbe4ac0afda39df1b7bd0ccd1b7f793310103324",
	"service_restart": "eba67d95d2760cde8cbe48285af8725cd6617851dceb28147a2b9d2fd3d83812",
}
