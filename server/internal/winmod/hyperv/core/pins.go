package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "ab235ea157900b4013595c5e7d830d1cf25aa4c5dc03b1200ef84554a2239bce",
	"inventory":     "8ba4524c3d58a3b2e2859fae5303934967ed08eba174b7da7b5a6f3bab89ffea",
	"status":        "aab00ac73d42db88fa9e83e3cbe44767a2692dea43d3c1453959f7aede260592",
	"tasks":         "29146034ffc55f99bb99e937884ac73509f2b0b437d067fbf363813e63dfb2af",
	"tools_install": "2945f008cde0ee08cb71a041ff04e18323987f3b320b79f90f7440accaaf409b",
	"vm_get":        "eb5b77fcdd96310a5b2bc7faaacc9d7a270d5ff2b4c2f7928dddb55bdb322ae6",
	"vm_list":       "b7cecb9626d14034a60b9ea845b9150715238886e28004f8180458a5a7f85b1a",
}
