package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "eacec64c2d46feb83f21ce971baabcaeed0c45e21d5f8198099c62edff1ae660",
	"vm_metering_set":    "0e001a6d5e9c3758871022552ed2c7325626e19c33257d3e5916bd76b3f158ad",
	"vm_set_firmware":    "354d4740263bae9e0ae856213f8b8c0cf8068802f67973f73460e4e6ca3b9ba2",
	"vm_set_general":     "bf69da5b047ba262314d7e6b743634b3f0a066afbeef514c0db7eeaf1bd63846",
	"vm_set_memory":      "7d0f1da3ce20bd9e805e03ccc41e79578e97f29f0413e36dbd47833122996d1d",
	"vm_set_processor":   "cef28e9a5e8e58cc5aa0dddae502f1e2390a20e6e4b840c22c1f12df18d31d30",
	"vm_tpm_disable":     "72e237cf7b156368b2e31530cb6fd14b94d8fc125e1237e7fc31d0c0df71acc8",
	"vm_tpm_enable":      "671b5f1722a7d4fd982ff561c788698ab6acc4f86d2c1bc22c7ce52c22bb33fd",
	"vm_upgrade_version": "8b182574b141a54ac5094d3a731d8ac91311b79c0de6151427e7a55e8fddc530",
}
