package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "9b349147fee0881125ab6968cfa23cad763ea029fde74539447eb5493c33a2a8",
	"host_set":        "fdc6a5ec285d2abaeefe6dc18714ab8d6a0b7c0b23ad8714f0ae33e2e87ad225",
	"service_restart": "2cd84b12f6ce1eac1e534259d5b70fe05414e70f51b2d24b541c495522dcccfd",
}
