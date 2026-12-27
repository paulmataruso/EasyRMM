package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "56126f3a8917ed00eb68b07ac9343cdd272481124b775f18ae227d3059a02647",
	"vhd_convert":    "32aded9e277026eff8d81497930138132e1793d6d0bdbd2f502326b09bb0a2ad",
	"vhd_copy":       "45bcca09518b2a60db9ce3279b702520edba03ff798b63f61baae608b529b8e7",
	"vhd_create":     "104d1b18c8115955cc4c563f128218f7f66a75de753e737db5408fca43931d11",
	"vhd_delete":     "80ccc27910711d5c6e64ec9eae9cd32131e749227c448e8149a68995e667f211",
	"vhd_expand":     "4b327a6f7271bb43c1abfd3d8c3324d1550a508f9067fe086bee44712a779556",
	"vhd_get":        "b1c6d149c48bf04446567d20ceca571266e8f1483eb04442ef21e3a8991a8a6e",
	"vhd_list":       "89f541261e61438abe8e5bc0bd055793621728c8b5cfc68bae10de14f7b9e17f",
	"vhd_merge":      "114e5ec1634387b9b66ff9f555fb67fd2a5acfc520ae2c6c0c1b7264c2f53f98",
	"vhd_shrink":     "0b1425d0ffc6fad62b5f04979ef6f0930f3a6c7ea3ece3c4ac92a7e90d140076",
	"vm_disk_attach": "8b8f03a9c502fc2daef21707768518c151064b29e6ec542880351e75d3441d2a",
	"vm_disk_detach": "5055b08ebb3088eca20b307aa8544b65d5e87a217dc2f8948a57b8f7f0e7778a",
	"vm_dvd_set":     "e2d8ec14d23e01ae7709cef2b78d352af521e7ddbebc730f9485628211cf4b12",
}
