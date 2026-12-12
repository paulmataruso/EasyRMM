package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "018e98aef401169d15e68d844ebfb2230f93a7496a1fe31f591aaadd7be27e0b",
	"inventory":     "8e7a99222391b3356cc219cc11651c06adf5a35978c1ce688a017a40c2814721",
	"status":        "df919b6af43fb45bb2a4457c28bc445900ce9524f096ca2d34405cccfbc7da50",
	"tasks":         "c4cac06da2fdd0e6d397504784d4a4e98911af31c4f8f6eb3dd99b1b7e57c373",
	"tools_install": "849131cbd7f6e7760a9187c4b5de2545b6ecd131fd6eb8c5971878329bcc6645",
	"vm_get":        "814be758ef139c6e5e262531443c3c61d49373c77a9b4dd8cdf3f3c012b573af",
	"vm_list":       "3dd9e370850b20099b65a67b261f4c1c192c8d44ab810289d88b2a1658073b59",
}
