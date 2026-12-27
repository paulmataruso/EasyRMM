package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "ab8e85ccd626adc59cf5eea928d6a5f2e65c7cf585eada95887048eef45c3734",
	"host_set":        "6bcc5f8be08d9d541eefd22ab3390c3a5d9d851f63ebf46ddb69f8b3e16d0c80",
	"service_restart": "290658a1a2684ee517bbaf205edf5f24cc1b60e7ba1d1d14a830699cf975ec79",
}
