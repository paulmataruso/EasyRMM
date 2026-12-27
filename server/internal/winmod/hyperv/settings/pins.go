package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "48a913c329d65f9246a65dd4878474d9486e7111c16dd7abb4a32e0e1f02d41f",
	"vm_metering_set":    "6f56287cb70e3015472cd66c9a4e122218dbeaa9ec5f6558696f2f7708d87155",
	"vm_set_firmware":    "02b6e21e94bdd70a17410c41983099aa68f8e69e70c6bd80521d5a33f19faef7",
	"vm_set_general":     "f15b67cce78fb02c1bca450730cf40e0e9e5dd96c8f733711f2be89b52c29780",
	"vm_set_memory":      "422937862838870283816426d416d4b6227d5f2dfd597df476f2934c25eb3139",
	"vm_set_processor":   "ec4ae99886862722de771445b085aff72a7e82d7055e9ab52a127601838deed6",
	"vm_tpm_disable":     "de9c6dd11a202d5c6cca817a542116067268bcbfb08b1f54535c828ec78f7eae",
	"vm_tpm_enable":      "a2253f5118ba1f8c58ef552983e8f1c420558756e0fbf806078f6a5b4a1b9d45",
	"vm_upgrade_version": "0dd8b50eef31df8b79ec716661eef8fe8a8d29e250819df07641258aeee0c01c",
}
