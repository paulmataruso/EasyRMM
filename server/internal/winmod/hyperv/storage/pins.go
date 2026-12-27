package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "a89da6849440c8a4f5cb680b36a42cc49c81fc03b5fd960a415ac84cc8d6fdd9",
	"vhd_convert":    "6bca2edd0c4f4593ed9e267223ced27956f03a1b223a61ebb86da3bea5844ed1",
	"vhd_copy":       "ad72305412e9183f0b7635c1945843a5bb31fb8976bd131d9f369f97cb89a102",
	"vhd_create":     "cf67804c63d790212391003302d583854a794c7a2406e1ebfe64c3935fc7dd03",
	"vhd_delete":     "c9c4523ddf262cc5ebc6d22b1f5fd9d0efffe056bf64c93b6a23645ceaa64485",
	"vhd_expand":     "cc94e1c7dc193ec4bf5047c16ac96593c6e9a605f207b8d758bde491923ccdb9",
	"vhd_get":        "dccc5b44cafc02cf0de0c795dc7bc0a6ac19a9112854f55a0de43fdb03ab72f9",
	"vhd_list":       "a35f6c334301350ddd75356a930f4aa670debebb7c5af5b9b1ff38922a04fbdf",
	"vhd_merge":      "84e13659fc3431b50e63712ac07669d62ca1c73c12345f8118c6e01f04b13b7c",
	"vhd_shrink":     "663a4b6c3b9cd100f6b8339c8b7d4a986ecef4b13020890f7b89e7deadc13a62",
	"vm_disk_attach": "bd93ba5a2a26b062a9fd57104397fc745bb543cf4196634f4af87deecf075728",
	"vm_disk_detach": "2ce021c633538f0a52cd81302607e314e91d7678e22c7d2ab445a1160fe72460",
	"vm_dvd_set":     "66682d7c10cde26046a69d8f5939bf14f8b81ac8d51895974b14bfea01540f57",
}
