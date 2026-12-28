package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "87c83f7c1b2ec940466a93f050375caa69ef24fb2426a760ee84beb80b12028b",
	"host_set":        "c6eb864194c3024e1bac1c0d3b0dd46ef863087b6fc39b3353a9d62c324b5cb8",
	"service_restart": "bd47feed440f38c5383130c052a79a7047c41b7d1ae59cfa3fdcbc8c2de56810",
}
