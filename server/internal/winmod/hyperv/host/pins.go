package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "c44a6b6908abf0149aa416243966352f69acfc2ed5186efc09811f195e53ad43",
	"host_set":        "b5e43c9e8123867c2c0f1bb9c8f86e20a7d4953f98bafbc30f44388d4edb99c1",
	"service_restart": "839c4061d374620b3a57712d1994b4c6f1d95c113f08cf9b6441311940d0a600",
}
