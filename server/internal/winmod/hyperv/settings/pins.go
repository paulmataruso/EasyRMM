package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "a8f7c56cd20fbe060a7c4a36cce965a9ae8a329286ec30ae1722df3f5b1d680e",
	"vm_metering_set":    "c26b873efa6b7a62f1f912d189fa5eab13e34cf60da282880b4f207ed8dcc45a",
	"vm_set_firmware":    "6abc6421e3d5884c6609d5613160866f94a4831452078d63091aecd661734389",
	"vm_set_general":     "c38ba97e6d8f2360e496849ae6fe9773935829e1e9941b207f6ca3b4e0fc58d7",
	"vm_set_memory":      "34de9d5e64052da3aa1e11b4c512e04fb991f046aa837bcc4c9115f1f20e876c",
	"vm_set_processor":   "edc5f4d7f20d67b0cd90d31caffc136e0f9fec83d321eddc1fbfde03dbafb7b1",
	"vm_tpm_disable":     "6ab79b4e5296e5ed9b31436d88a9172b8f93bf3b7a23deae9a00bfa30d7e49cc",
	"vm_tpm_enable":      "0aed71516a03b17da85a3cc53d360b8ecd670b2d4278651a02fd3e1f5432aa1a",
	"vm_upgrade_version": "7b17b7cdd07527658a94bab4cadafc720542dcd44e0004c5b7201be2c98a565f",
}
