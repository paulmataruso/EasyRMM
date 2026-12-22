package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "520b3a822c7b619c8b408e1aceeb2e84a7760a8c89d92d7a7c9e01dfbfac2dc6",
	"host_set":        "8c745b2c6b58fcaf15cd7fc5940ae77868e4bf09d926c91e4a5a5417420fc2ed",
	"service_restart": "5aa76c92d7b14a0a60871b11f6bb5dcc06db1e08b038f8e529a594ee34eae6c1",
}
