package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "5587d48a8ceae4f69d994df11db77108f1af11603933e984eade757588bc2192",
	"vm_metering_set":    "2c7984cd94e9b64c5244c56a46e6270a40105e73233acf4db78b2b56769707ca",
	"vm_set_firmware":    "6323941946956f378c924432fc4172b827262252708ae6a94d00fccc23bfcb86",
	"vm_set_general":     "d96c09c39b128e44beb8cde83def07217b6353830ef3e68553fada2b52341452",
	"vm_set_memory":      "6d456a51c5a352acc1598da4abd6443bb59b003c8284bc4ac039dd76ff87dc79",
	"vm_set_processor":   "b8aa4d1522ee6081d0bbc7b519e0330afe67479fc415db4ab93f8a243f6a1e06",
	"vm_tpm_disable":     "7c2aa4a924bde8ab156b82d7b06e168ea410147816d1ed051414e8d68a5d40c2",
	"vm_tpm_enable":      "373200e7209cedf8c2a4fbd9fa0071426513e9c578198276dd34c9c627df1370",
	"vm_upgrade_version": "3890c38e4b2f185f08443bb4defdf36b04c480fbd9815896f0dab637c9f97f29",
}
