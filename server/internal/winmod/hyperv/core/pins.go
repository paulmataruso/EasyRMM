package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "417968cf1e3949ead8ac58d43a4675347383b55d7463b447e5f2245df0522364",
	"host_enhanced_session": "95c2704d7226150bd0ea0c4219fb61d34990f735245b43ddac27c7423fcb7a96",
	"inventory":             "ba446db04c4fc7d000a2c6354e43f71dcf97b6bb67b375fc9fe8ffba7a69328a",
	"status":                "eac7114e53c710db10a036c0b0114cbc8129a9d29a91d4c5d8764574c0f10b5e",
	"tasks":                 "1b30cd94fa9d9ff05a0a433fcdc3b2948afed84726734af52e55fb16ec12cad0",
	"tools_install":         "8241f15f2c53f5a3c366fdf48705245f744bac7696fb0df36170d3c3cd3ba7f9",
	"vm_get":                "3793df1e079978c7348e413bfae692ceb09a002ad31177468885ef4582a09206",
	"vm_list":               "5f83d16eb812c76640e17cab076ff2565f7d306a90315c0ff6839c9f39e04779",
}
