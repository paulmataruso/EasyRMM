package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "ec83125a35d384f89539475b14db385310cf0b401fc68673df2b52ab08aa884a",
	"host_set":        "ca7fd949a9dd8835bef4d73eaa5891aca02f5041f41c60f96a44464db607eccc",
	"service_restart": "c28938a9a4a98c72b6ec8404b01c2e9b036a4c15f170646dfe207e7d8bb261a4",
}
