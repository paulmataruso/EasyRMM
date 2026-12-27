package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "313fa067c39e9588b53f41e78e0919bdefb1edec1d1c7f5b6320dcc4246f12e2",
	"vm_metering_set":    "0cd88b08c76d1dd323be143be09dc5e4b9c80c7bb04e083d27f6052d0c8d18e3",
	"vm_set_firmware":    "faa9413693368a599f04d65f6b6c7018385fbc9cbcdccc88f5ecf4a356490f2c",
	"vm_set_general":     "3266dd88d329a12a202f37ce6a82449d334ab87967aa95b905734dd08fb1f473",
	"vm_set_memory":      "c00f13204de1f43b51d9327d0ef7ae24d500c1e5c9ad59226e2135e024ecba3a",
	"vm_set_processor":   "41f4f7421fd05ff64c9990114696d2801a1ea1eb325fff0eae8b76d917560362",
	"vm_tpm_disable":     "057db86492dcc47356c9fd29f752087eb903f13202c59d3c6a590066a10eda7f",
	"vm_tpm_enable":      "49152e4acd727ae58f7efd682d0c057f3447b96295eafc84132429a3bbbf49c7",
	"vm_upgrade_version": "18e4dc8102bd3592093d11aeef76a330eecc71a5e5b8acd2e0c6804925e16f5c",
}
