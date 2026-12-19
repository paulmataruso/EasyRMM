package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "c81cc457fc237131539afafe1bf1bf222ce4dcfd1eacbc3c3398263a47e29e61",
	"host_set":        "b182f7f42bd6b6391152fd222c902f1da0f802e28d0d5f4bfcbb53e3f881e0bf",
	"service_restart": "e3e6e985cce80729011c4baa8e3330d3760ca065cacfc751ef2aa3461781886a",
}
