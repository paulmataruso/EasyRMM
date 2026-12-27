package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "2c1595d69b9bd52d26f02a5a6fde4245daab9383268443884fdcf28b8bfe8a2f",
	"guardian_import":        "7978671b4e5ad87915f1b8b31be296c0629823d931a9a901c783a0665ad14d4e",
	"guardian_receive":       "e2e700547582792cbf6ee41c132e3bb5d81c83affb741242670819842733460d",
	"guardian_remove":        "b20ed5bd96dbdadadc729983be7849f1e6f3936d7a7e5aaa22c55452700008b8",
	"guardian_send":          "a1121f78fe810f72ac7b5676275105063d0b90a1f5765a673dbd8ac5f094c296",
	"host_guardians":         "e65d39dcfa6e59f9e371bbce57f92d9cd2350a831459d1f11e875aca3813118a",
	"vm_tpm_grant_host":      "14b2608f27253e46d4e3d1c2752aed90649ebd3bb09f407bf5482793705fa72a",
	"vm_tpm_status":          "9b766c0c72f19b7b28656499a6197655c50a5527c1dc6d4a54c2841a5073422a",
}
