package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "460c787e7fe909d68024dab3d62ab85febd70dd0cf7daa16306c3991ba9a657c",
	"vm_metering_set":    "7fdfa03ef022731ca8a0309561d79dfcb797fe349bc273abb18e7a80e2a6a3c7",
	"vm_set_firmware":    "b9a2850baa859978e51b3ebbf8f81e51c198f7a8a32b5afff51a2441887cb04f",
	"vm_set_general":     "392435cf0b4db11d24363c24fc8a1f5af1a18b1fba5ff4ab579ce9ff3a114ab0",
	"vm_set_memory":      "fa9b3139419ba7b71f4bd03c672a2bce53cea27243c1432271af454352e872e4",
	"vm_set_processor":   "e92407f46d60b83bb8e0de1bde8cc7957bdb9bc09a8bfeef0e9a29a224d0efee",
	"vm_tpm_disable":     "3fc32e16a96fb0ab97a1addc0bda37a8102778cf6e7c5521d89b6646f656e42f",
	"vm_tpm_enable":      "c0b6c1b9c27b40e21f9b3846ea5c0b3fbae0721199bdd9e8113eaff29dd5dd0f",
	"vm_upgrade_version": "b716dc6697cee329e5838bdeca2bc89add73e48eaa3b3b215de947447a1da256",
}
