package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "ef2b83b0a32fd9a8e41f8d4fbaba7fb72820ad58cc9c0c1006f4d16f74de7b2a",
	"host_set":        "b0a5d184d5bd6993a096b6605e4f99e99f69a3ae544cf0520d0a12d4fa7692d7",
	"service_restart": "a7c8d232d332b27f0191c7669699a5e586f0d8b7181bf946cfec38346652c2dd",
}
