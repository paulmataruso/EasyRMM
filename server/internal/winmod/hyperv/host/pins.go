package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "f7f76be30c3d08a48fbf7390cd73f7f489407bf9a27a43fa196b5838a9557c96",
	"host_set":        "2bbe9f9ab3512922b634f076b12112aaceaa8dd131dbf24d254bd2c59d94e49d",
	"service_restart": "9163a88ba16e8c0b8f5771188fbe9243b28d9ea60dcd1a20c5ec286959a61e21",
}
