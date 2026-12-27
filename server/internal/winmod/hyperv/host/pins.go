package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "e6d26d424612bd072b72e3bf968032d1b24500094b3280a307e83d2e95177894",
	"host_set":        "af0356562b43a0c72dbfb1a2bd9ae3154580258ec2d1908537b65692a5c39ff6",
	"service_restart": "58425b264762502ab6aa4ea54c6bf7fc3e1fe22a8930d48949d50de7c3c6eb81",
}
