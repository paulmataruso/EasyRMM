package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "3e0dea5992af3afb2499cdab49d8f699db037f3ae10172e9aade271b7051c36c",
	"cluster_status":          "651abcd8961757540fdcd61cebaba0a8b90cfa26a85af9fc3118bcede8b8812e",
	"cluster_vm_move":         "347da2c47c974dc6a77e29194bb4436fb3ea46b379ab76914cbab20ad98c4794",
	"cluster_vm_move_storage": "478ce5ca1b8dbf637850dfedffd84fe0f79b3205998f1582e1bf82aaaffd801d",
	"cluster_vm_receive":      "750d7de29d5ccf556d8fd2721e5054cd80a4290383381d98b724c920e4a7f8d4",
}
