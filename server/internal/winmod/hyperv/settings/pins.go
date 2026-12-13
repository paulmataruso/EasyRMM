package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "b2155d12bfe3d19328de8f1036e7200e651611820faa531666efc72e415be1d9",
	"vm_metering_set":    "fcf6357d65d33b484280b8f446a92f6a2f517e116b7c153f8a475f7c637a3c20",
	"vm_set_firmware":    "9f89230a0f80dd32dca86267a4702b4c1ad5a3aadcb2e54b96f7922c48096800",
	"vm_set_general":     "c4af3dab668ccf9b3e7069b9c7175034d11662b08daead7aca790b213986140a",
	"vm_set_memory":      "453af1d4a1aba73444ec368272a547e2abb2b26614a51f21fa0633ac71eebb90",
	"vm_set_processor":   "bb47ab3d15805ffb8735010751398c667c0e3b0f2de1594e7ea840d9c9d72975",
	"vm_tpm_disable":     "452c4b7205f224d5dd29ef29339f7cef7c15242647cbe437773803371325bab0",
	"vm_tpm_enable":      "9c536e2de5199ae1eeed40c0ec62c1a0f19c2dc48b4fe76f8c98e74e289686d4",
	"vm_upgrade_version": "764f351435c880d47b78dd0a78606532e37f147e415845e04177cf07f7936c64",
}
