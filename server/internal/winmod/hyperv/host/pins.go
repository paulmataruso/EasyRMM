package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "d0e49a3560273f24a34bd4d8579840f70201b246c610c3c0eda5948a18bcad23",
	"host_set":        "72b31abd43c19f46a47e6bc9aff7602691bfce073bd6214a896d88d1df247863",
	"service_restart": "09ff621cc444d7dc1a0dc251313f9cfd3df2ea3b39ddf7847966e9f97a19336a",
}
