package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "dfe2dd4017bdc31cb766fd0d1bbd04035983db9a54bed58a2ce79c2f79f6f8ea",
	"switch_external_create": "841893652cb2b0e4b6247564bb44def1cc9df6088262a901eca1a10faf646741",
	"switch_external_remove": "129c45bcb9f4bd05fffa37a544b19d7accb6d1af859120a04850ec48a9d47ad9",
	"switch_external_set":    "e60b92df7cf660e85860d0d82e8489ba58522abcc5693b6895829bc8b8bbe9cc",
	"switch_list":            "63b92ca606e4d698901c3064eb07708696204fed6f94f7566210deb2fc37e023",
	"switch_remove":          "c7570d9bf391412882f156f1f381fac7964ff3db540284805d2ce3efa49937ad",
	"switch_set":             "b407fc32aae1b115856025d71046497853e84c36402213ae9e860e6baa11ea3b",
	"vm_nic_add":             "24cb868cd42f6b780caebfa80d0eda6a2252199dbb37fb84576885086dbaaa76",
	"vm_nic_remove":          "05f8d46c8a5f7de0afdc31529cf6a55f487ba89ea13b9ad0176517be5b3c0660",
	"vm_nic_set":             "2d37143877ea0ecfc2712256a61e36e2efebe53c8feef0b19db7ea442e945aca",
}
