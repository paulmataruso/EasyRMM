package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "f62947cb32c55ce9df942602dfc8cd2cd60c03d66f59080cd9a7fd6a4dc51588",
	"vm_metering_set":    "d301539f84fab3ce56a8f3ffc9473de92130ea7264b28296a99ee62b31ec551a",
	"vm_set_firmware":    "46be5de715f62394a9b028b7aba9487c5539700578d5a1d4e293855e92390f35",
	"vm_set_general":     "143fa4268ae741afd1f2a94d2fc17090bf878b914e7202af2eb8f38b25d8bb76",
	"vm_set_memory":      "15ea9f11f4e800062dd18019e7ecf8efb126ab9aacc7014029adb5414b06c71a",
	"vm_set_processor":   "b82607058697201dcaa3ef316c6d32f633ff45355760d8e594ebd9f35a6d3a67",
	"vm_tpm_disable":     "05fdad122d32b0ff3d694c03a8be958c84c7e38cc135ff5278a3395615209321",
	"vm_tpm_enable":      "58b02ed45cf2b3b3d12356adc14ffe2e8af053537589bed8d067eb4fc404f491",
	"vm_upgrade_version": "80e95198ad25f7b24d10e407ce666b5bf1213c383433a01e409653e009be66ba",
}
