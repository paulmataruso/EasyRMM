package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "a783d7ea50a35fdac24653c4e11701506c7f9f1b97d0ace9949b701e04fe1fc5",
	"host_set":        "051b7a21803d8629255013aed04a31d957dccc250615c0670074652b4ec77e5d",
	"service_restart": "e22b96d3e5d404a0e5a141aaa6fcbbe4336149d50ed7dae42a17cf8f91abae22",
}
