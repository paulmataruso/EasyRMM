package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "555ee4fa30bd3fa40a376a09559b42a09e46e62bbc0750c8d1d928032cba3fe8",
	"vm_metering_set":    "6475e73c9922a83eae1adf790019f17c70a254bde6c7ccf7f376c76ca0d48d71",
	"vm_set_firmware":    "d957d85e047dcf20485cbdfefc3481bc424766f3a47833349fad8fe09d0b0d2e",
	"vm_set_general":     "b9c2ae8dde354cf73fa481eff59743197ae8daa92ac16c4f520275e8e3a432d5",
	"vm_set_memory":      "11aae0d9f2297274de409f5e7340b4942876f36efd99e21ee97e2c1014507c7c",
	"vm_set_processor":   "424f7a2682055538aeaa566ba701f2acb599c9edab26bf0ea278146f53a7db2a",
	"vm_tpm_disable":     "c0bb605472eb9cfe0b142f3cde6fdadc00132e93ab40113f25d90b9b4b70a6c3",
	"vm_tpm_enable":      "9c0e20f587e75044488c433dbeed3fd1028d219c8f83a9c2fdd66971e7c9c24e",
	"vm_upgrade_version": "0d7f74394430f8020245e0dcc308621a5ca01a0d4a5dcc0ac9ae7d18c6df6b4c",
}
