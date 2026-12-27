package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "dcccee6a7622cf100fa55097176d1c0939916565f68546ca9f5cd3faeec9fe90",
	"vm_metering_set":    "d17bbda45225ddc481c8a4eef8814b2e8c9fe8a0fe27463b4d46c81ac4a11c2d",
	"vm_set_firmware":    "4969a3ad904ce284b6d8167e84d60743b958d0264f5981628c3319cb260ffa45",
	"vm_set_general":     "50ae366a1105a0fae3b3f0b67f67ce18bfe09e59753792fd28e20e9842bf9b0e",
	"vm_set_memory":      "58fb2e74af33d89d1e6bde165f34a2ee7c999fcfce0625144bf35a140ea9c4fa",
	"vm_set_processor":   "cd1f1b06ae5b99538d1f3cef795bc5caf72d3c83d369f9282169a40663c73f46",
	"vm_tpm_disable":     "6cdd1950127bcf3b7c1266abe004ba57653d07d3c88ecc846b368ac24ee83668",
	"vm_tpm_enable":      "e368b564b49ab8e61dc18f1837477c2aa95468ef30de00ac766ea54a230ad994",
	"vm_upgrade_version": "d568704f1bb04cbeb43e817dda1ee9254b63ec36d84483a30cf457ac2492566f",
}
