package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "08e4bdcb6cb06da24aea4fdde868920248282e094c127ab2f2d2d1317f8f4c60",
	"switch_external_create": "9d513c07d24e38aa145ed705c08d2533a23ba861849429c971e646c02e8da8d8",
	"switch_external_remove": "2734b1166ebbeeeb34fddb1cc70456e31d316a1a52038c86f45fab06cfa7b06a",
	"switch_external_set":    "ee6b7d3230d5f67b4fec6c6d8663f489c4e688537c6d3d72cd64b01cf23c5cc5",
	"switch_list":            "ad1ec7c4caee3e9656f454f805a997e4d8759d5ed65002c0da4701370ff5ce9b",
	"switch_remove":          "8d569b7b4015cf8ff5a898562997c6ef3d3237ea0e1f1e39bc02cc2ac5b38b9e",
	"switch_set":             "e0819c8574d868ae55d747ca512bbae88e219eebe0055579e9c74b99a0f12d5e",
	"vm_nic_add":             "ea61498d270ed075f095e8b357d8a88b3158372c6efe8b3894c535096263925c",
	"vm_nic_remove":          "c1100ab545fbc0d746f45a654ace54ac14d91288e8f2791b5f882cf97649430c",
	"vm_nic_set":             "520547b7b747b2747e03da1f21f326a4251e1a4c7dfa0b08dfb55ea6662eec7a",
}
