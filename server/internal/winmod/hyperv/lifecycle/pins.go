package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":          "c8038423f6496e8d6044c7f892a0f463c73fa1fd54118c0c94cd2fa13d07fa57",
	"vm_pause":           "f2eb2cfbe8103cef89f8ee8df47c2fe898dc9a5ea7ff05bbb312834af8698a4d",
	"vm_remove_old_copy": "99541519aeb92f9411d40a4b4504a170aabe312aae0f71751ab6ef7a8190551c",
	"vm_reset":           "33f6ac8ccb5824cabdbaac5c894d1c9ae919531102089c8acb9d269e1fea137d",
	"vm_restart":         "8aa886bd5c0161ca6ad67f753c464c1fbbf8c4d249757c642f313bab72f50294",
	"vm_resume":          "fd453fe93f0f89e9e004931196a975e841013f951ffaa8906aedbc8264b19988",
	"vm_save":            "540c51765feff01bd36cbe0a6b5c32903e8fa5c9989f34942a038201a86d3fbf",
	"vm_shutdown":        "06ec1561fb1ae77258ab3ec4a37b4abd3e78b43b831823beb4090dd72e8560ac",
	"vm_start":           "5c1d01bdaafa3b3cf90d3dd6414044bd3eda8b7b3a652eee2efa0754f5db70f7",
	"vm_turn_off":        "9fe65b7001a335cb31122c64ee2674cf982d7756a51f836c779bc0a9bb14f032",
}
