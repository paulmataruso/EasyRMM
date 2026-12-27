package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "5941673f68ec839bece8c2ab960a7550dd66aa859f7e1e6f8da74077a00ec22e",
	"switch_external_create": "bbf5744c53f8050e084cf638d4534ee9f0107cfb271dd240dde683c912a2966f",
	"switch_external_remove": "c4d10f6c4760e57225a390bf1a29401baa0984b500373170accd9326946eac16",
	"switch_external_set":    "da841e771ead4c64e3d8c4e48dfbf4798f68098ec3239fb4763ed2520523044b",
	"switch_list":            "216644660653da236314db503a81c11f3672aa0b2783a43ad98a02a8614ad445",
	"switch_remove":          "eab2b5c7c95a37a4bb9b2140c66c3da6b779e181b97138cdc022336d40abe7bd",
	"switch_set":             "b1ec4e189cdfa946ea6c20c2937f93aaf63ddebd8f748b60fa93ca827903d405",
	"vm_nic_add":             "f258fe3f6c71774ddcd53049aa9a95819e3f9c4eed70b145a26cf6726bd5cd83",
	"vm_nic_remove":          "25469a0ccc58755b9cc5e0128fd0111ec90821362949ef10da0c884c1efcac6f",
	"vm_nic_set":             "03cc393a1e0b746946a9aac154ec90302a21798f5442e59658241c167b50ecf2",
}
