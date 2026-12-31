package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "078c4fc50d0099c461a1cb00b4c6bbc1d6a69e5315240eb7a9c816a53cfc6cbe",
	"vm_metering_set":    "d9affd1ac47f614d5d3583de3545f7df2fca07bf4c8306eb771b8780e1837b4e",
	"vm_set_firmware":    "d9e5a139e2f0556330eb41f46449ebc84b4d3549472951f2cb5b0b4b9a9ae567",
	"vm_set_general":     "c5521b3e38c042fcb274ad92ae80993fbf5ce599efc006392af49ec007c164a7",
	"vm_set_memory":      "4eac65db67cdc2eafae215dfef74e1c6f813b8a218929bb7c07445ef4e464e39",
	"vm_set_processor":   "fe2622a349a27189a7e96bc8a9c50b9280fb3014bf5dc13fd983465b165d2e74",
	"vm_tpm_disable":     "657f5b9778179676b764e12fe6121ff573968045507fed35a5e3eb1a051ebf0a",
	"vm_tpm_enable":      "8244583d4f78d6a833fe71df6be32538fdabe5709ac7981b6288ca27a4854ebc",
	"vm_upgrade_version": "cccf5f7becb5ab8c26c0cbab792e6966f8e7e7d279733d0705a8e9f8e9a69541",
}
