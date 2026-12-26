package nps

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"clients":  "087b133aa29ffc08458a969bc73f5fa48e8a77708a20ebed0df77a43c79535c0",
	"events":   "77beb17fdce37efaef9a3790167e5c37b5ac3a908998b7c4a4868c49b7385329",
	"policies": "0c2a181742c483fb0136d720b2257a92a797487d9e4ebd0f3786daac5d2ebf6c",
	"status":   "13ea1fc8c4ab32cc2409c050bad88b50c577ac49c0bf51a11e885f5d35cc7908",
}
