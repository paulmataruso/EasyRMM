package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "75ba3747e77c8a1af670d20ac42de8b7af03a2bdd754aebb56a5df9114ed4528",
	"switch_external_create": "e3ea50c2e3331cdbd81590942ee81f2f63bfa283db31b21e5833389056931902",
	"switch_external_remove": "e99425e4333aac8c7f8426e79df12cb3573b5ef936c414aa5d05cbd2027002e9",
	"switch_external_set":    "a9a5aa21fcddfeaf3c44761d14800273e29f5e838d9d345ca55c3ee30cee32e2",
	"switch_list":            "b4038ad70dcc454db9898648ee713c30addedcbce4c2756d64e40063cd58aff5",
	"switch_remove":          "137cdc0730de6426ed3c74eb8bfb79d4619b4445680c8047a2ccdf83da6c052b",
	"switch_set":             "390381a62667ebc15fb6611a8f37b3ddd68759e5c1c13631de74b9962b8c8989",
	"vm_nic_add":             "e8f339cae9203ba8f522fde64ca790824d2e939c04d5a6b6366d05fcb57c5f11",
	"vm_nic_remove":          "5e06d682596c4c4af0966c446ad8a8946f9862b53195712f0cc37fa639a53160",
	"vm_nic_set":             "db8e9b2047d1a92ab74f575031473f4a474f7208ba1739b6b78ea41e588f1181",
}
