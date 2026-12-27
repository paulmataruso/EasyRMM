package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "5cbd1ded1679e0a47e8a7e7e185eec6ec2a26ad7492b202389cf0b4fcfb2c562",
	"host_set":        "32e55f23e960f574678fc2f4a95396df5feca2b85fb261d4e77340c2a5c5c0f5",
	"service_restart": "feba0febe13c9dd8ffa78835908da93c9c72eea47a93bb1d39f645b6325a8a37",
}
