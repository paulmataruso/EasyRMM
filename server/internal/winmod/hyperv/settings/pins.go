package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "0bda73c01236d96255015b9ffd004b9555caafa03e968a3767e0894e7b5bc792",
	"vm_metering_set":    "4a672ed194350bd1325c18c186a4496ac03e90976da9c50b7d23bf148b2ab964",
	"vm_set_firmware":    "5b81a82abe6bac655f8781ba1bbbcfc0e07bd93c01fd1bc27f38ca0747f777bb",
	"vm_set_general":     "13b471afbb220d96a59548151f7755e672907e2232602bb45d3351bce43cb037",
	"vm_set_memory":      "b53b0b0fe2940c16521efe2cc004ae37b01de285e35ec61af4fa0720e1f9c4c4",
	"vm_set_processor":   "f704fbb9664f2d1bd36e7bbd849fdf2b8087e44ac8819cf7f0d75d0605e8febc",
	"vm_tpm_disable":     "1007c7f020657eb5ebcd49e1eb387842dc8d9854082285c4367436b8a011babd",
	"vm_tpm_enable":      "598b78779cc8d20b8d71d6bc1d7893e63bc18a39c51f43924222d8b28714964e",
	"vm_upgrade_version": "38dcc0464d34b4bbc589169a19c1a096f39706d745f5b6aed6a7ed672e1a5332",
}
