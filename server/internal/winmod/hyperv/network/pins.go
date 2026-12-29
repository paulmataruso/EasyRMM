package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "a7cabbcf1a770ba7df6c77293de0eb7235ca3b3ca0270168b7db3ba27ca81095",
	"switch_external_create": "598e6194ded54785d3840f207545727adf996d5e28d3951c6dcfe5212b7073d7",
	"switch_external_remove": "d09952a89b91d15dcd21bdfdf2f3ad9911554bff54129d155b349b68cc14d782",
	"switch_external_set":    "3595c29e98977e0ca4260cb0a38dc503a7516d8047be21b478c688a4237564cc",
	"switch_list":            "7bab9acfa61857d815c6ae2d99d7c177a6a32fce42f753bb356804027c3ed432",
	"switch_remove":          "0cd097832dd348fb9647dd08c2db49261f2db7b2480aeefaa8287de17f116df5",
	"switch_set":             "152e96298cc032e45f3559de8b5e3512e96334d185d52230058e0dca67ffb144",
	"vm_nic_add":             "c80358035b3cfa041f9897ac5161c7f4860b77c313d8e9eba1bde7b5400b3f92",
	"vm_nic_remove":          "0d79c7fa55cb8c6cef62d7d3d225151629987c9582cc3c260b8774e8e6688099",
	"vm_nic_set":             "e26e5d7def906c16df7d4ea7c087b4e854996acea52ce828b2084ec78bad3ff5",
}
