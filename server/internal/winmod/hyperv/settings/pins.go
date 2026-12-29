package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "f95883f9934f2081785a1fd53cabea7c229e8f26c69ad6ba1b8034ca114157be",
	"vm_metering_set":    "61314771691d02da53a19188629822c8e7342aa06b8400a15067d774c3e735a5",
	"vm_set_firmware":    "365928a7049f361077dd97dea41c5a00ede53fcd216bcc1d2bb2ed5a2cee356e",
	"vm_set_general":     "38ad1738f4bbd39d5360ff519c2ef13bb54cbb8cab66c01dc56a1c06acc0e1fe",
	"vm_set_memory":      "b7d8f0ce27f82562e8d4d0416803ed012c9d7f555e0968b9f16ff046fe7937c1",
	"vm_set_processor":   "2b7810d63acf4f043a975916eaa850b89b450dbf9b29b417d09906b27b77cfe7",
	"vm_tpm_disable":     "b3f284794e5a492d91fc5c58168395650e680cc008df13e826e877ceb73c460d",
	"vm_tpm_enable":      "2ca3f5e580485a98b1246f0ad3ea8fedf863b50f11a9cc76123ab19e2d6d4661",
	"vm_upgrade_version": "2b52dcc63bff0dec5cc0b15c1ab826aa9270a18e879cef6956127054ee4797d8",
}
