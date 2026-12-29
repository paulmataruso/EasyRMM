package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "deb08fd68c6c7a81c59d4aca3835e84ae32d41c8c89ae98633454f967b96cbf5",
	"vhd_convert":    "6636a887fdb71832e8e80987394faf59d8f53906ff8e9a2941e2fc186a7f99c1",
	"vhd_copy":       "6fdf84f4fb38f890bbdb3d256fd0508817458e344974d9e3e73facd8f7b43320",
	"vhd_create":     "bcf031b0bd84128440383fb34871c0deb07dd9852fafd824b12381274ede3815",
	"vhd_delete":     "23276986283d49ebea96d8793420b4d1139c342d71992d8379d5ec53f9c58dbb",
	"vhd_expand":     "340470e540d7c3196be7556a3fec764fc24847002454bbdea0e948220e47af6d",
	"vhd_get":        "2a3a462695c9e71f03fbc80d1e4ad7fb9b58645ccc88ec1347595d1d5c87a7b7",
	"vhd_list":       "bf076a15807597c85b5b0bf0bbda81e2c2acb7acf260d04d9e5294d77d1d353d",
	"vhd_merge":      "71017eb6eac03c4f41292461f766552a96c49c26fc4488c02e3c2b685d6639b8",
	"vhd_shrink":     "9a4013cfc906147f1b77f2a11cd0fa480350ca0b1a91954fb7d8c443f61a7a39",
	"vm_disk_attach": "ef98400d8422a51b434091e15808e4d208f78ffabf246cc4329b1e6e4eff4646",
	"vm_disk_detach": "a2c6151aaf4fb7b09c523c49ee8754bdb716b595ae825037a963051e92d071b3",
	"vm_dvd_set":     "6eaf9ed46ef44a25a318b1198e31c23074047993ebc55a45ddb8fafbe112de67",
}
