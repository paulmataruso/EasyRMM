package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "59c60ccf7fa720fe4163bdb5e8bf390a957591e1f8bee5e8701494e2ba5ce7b0",
	"host_set":        "04f33ee96b1265806705b44002cf8a15132f8bf34f43113c121a5bbf2e6e3b96",
	"service_restart": "eca56defd3706e715ddd42581409619ded3a0f42feff4f331e9e45f439a1d1f0",
}
