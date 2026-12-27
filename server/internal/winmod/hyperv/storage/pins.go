package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "7d988919a5535beccd2db222bbed2cbe94cabaf7313ff70442f0b7fdd9399c77",
	"vhd_convert":    "7ecb05933c43edd4ee331ad1b49951eab831bc54ab4a3dcfabb726f3a7d201d6",
	"vhd_copy":       "0e5d6627f4cb013e2c4ead7bcf950aa29d15533ff5625d6231c178219865c083",
	"vhd_create":     "48495c70ebabf59a11413d53f505e8014f8509d626d929dd0a17a9ee9a28803f",
	"vhd_delete":     "80ccc27910711d5c6e64ec9eae9cd32131e749227c448e8149a68995e667f211",
	"vhd_expand":     "d522f39e571b6dc8559f5c590ea3c7f10e96b06fa6064f514878ebabfedc03be",
	"vhd_get":        "b1c6d149c48bf04446567d20ceca571266e8f1483eb04442ef21e3a8991a8a6e",
	"vhd_list":       "89f541261e61438abe8e5bc0bd055793621728c8b5cfc68bae10de14f7b9e17f",
	"vhd_merge":      "e3c29231ba22fb72781daed87906afbc98de14f93c847e284fdf93eada3a9daa",
	"vhd_shrink":     "eec85779d3fcaac4edbcc2c2711ad8f804777831e5f048765ff97d91779af690",
	"vm_disk_attach": "8b8f03a9c502fc2daef21707768518c151064b29e6ec542880351e75d3441d2a",
	"vm_disk_detach": "5055b08ebb3088eca20b307aa8544b65d5e87a217dc2f8948a57b8f7f0e7778a",
	"vm_dvd_set":     "e2d8ec14d23e01ae7709cef2b78d352af521e7ddbebc730f9485628211cf4b12",
}
