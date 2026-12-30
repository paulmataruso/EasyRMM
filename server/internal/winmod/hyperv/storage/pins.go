package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "6cba294816a7c295c48ec887bdf3d2d937ce2b2cdda7e4c8e214ccd6f3c65b08",
	"vhd_convert":    "8d14dc619d7b220c50eeb3109148ec10dc3c0a9a6c9992e40242bb6cc093e643",
	"vhd_copy":       "825ccf75435244903ae28b419d0878cf4bc9489a5e92e65d954cddcc4e82d340",
	"vhd_create":     "a60288c0c0f3499862dfbfe25a77f59fd6154034b48f02fa993a66461a19b802",
	"vhd_delete":     "23276986283d49ebea96d8793420b4d1139c342d71992d8379d5ec53f9c58dbb",
	"vhd_expand":     "68b6a62d80020ec87819ff5fbd01a0ec4ed550181f483e578d77146854d57afd",
	"vhd_get":        "2a3a462695c9e71f03fbc80d1e4ad7fb9b58645ccc88ec1347595d1d5c87a7b7",
	"vhd_list":       "bf076a15807597c85b5b0bf0bbda81e2c2acb7acf260d04d9e5294d77d1d353d",
	"vhd_merge":      "49ee7352bf876b14ded276dcd170e369cac5f2364e4ddc9bcfd499c589ae0534",
	"vhd_shrink":     "bec7a79e1cb37c25c837e54c21899466eeb6c803a77e95509ff64d1a1baeb88c",
	"vm_disk_attach": "ef98400d8422a51b434091e15808e4d208f78ffabf246cc4329b1e6e4eff4646",
	"vm_disk_detach": "a2c6151aaf4fb7b09c523c49ee8754bdb716b595ae825037a963051e92d071b3",
	"vm_dvd_set":     "6eaf9ed46ef44a25a318b1198e31c23074047993ebc55a45ddb8fafbe112de67",
}
