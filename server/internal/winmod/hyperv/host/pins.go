package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "a4cdd2b19188ce95ddcc1d2558d4e6a8cedd6a7d9401b78e2f8e342d73453795",
	"host_set":        "a3cd6309af51715f367f2323d884969687df04f7ff7f70f5c9e0f10a66331b12",
	"service_restart": "7858208e18eb744ad399ea0f67d0d4ab8a3d5c6ef3016829fdb3cf951ceda3b4",
}
