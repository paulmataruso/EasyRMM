package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "dddded80e7c271f4b9da4d4ed0d16024b41ab83389873cab1b802f4f160b7065",
	"switch_external_create": "fb39553a241ee5e2c4794f11397cc9cd718814dea7d6323584b8c6798f564e97",
	"switch_external_remove": "59e1b5182646814983b274e4e5b5393ce1c7776d5189bbb145c207356e3bf01c",
	"switch_external_set":    "76f45a1fdd9545761ec1150f92a949b8bf0d7a1868efaae4e639606c8b937196",
	"switch_list":            "ec548519e4b2cd43f14bba92bced550f7193ff7e6a2bbeba398b98cfa4838282",
	"switch_remove":          "d773a53fde22e5e5befe81df7da9d96fb866b783e4f96bcde8e59ea7554b1db3",
	"switch_set":             "de90ae8cd434a9d04b2aab8442b56b510d61ab3482f223eef4b35c687c0eb983",
	"vm_nic_add":             "470ac8e67c7b1950bbbc4bb5bf8ae68ee1e79598a28ef36789b17de9488fac93",
	"vm_nic_remove":          "1a6b6cb4ee25cf82d89b270c23efa090684640630a60f5b9c78b128f98d4e2dc",
	"vm_nic_set":             "847c3f67710a5e5c22ab2de541f43894e81bc056a599c5189c6a8fa29b146322",
}
