package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "ea1c4ab752435f579eaf2b5815ec6bff6f9ea466a959785bd6548e727cec3ffe",
	"vm_metering_set":    "90437bb615b52e1c1a90feef0cad9f4e77651bd21be478b54f0ca7cfeb2c602f",
	"vm_set_firmware":    "123f2d8fe95262dca25bf19558da9b994f381c7b2944ec40d8a948d4a3f8c0d0",
	"vm_set_general":     "5d71c0a17c4803b243f0f9759e56bf20ee6882a928e7bb5920506004f5b315ea",
	"vm_set_memory":      "c6b34d9bc25ddd29bbf55b82510e38fa0f61d2c7d3d157222c7113d8a9faf8cf",
	"vm_set_processor":   "ece32017044afc5c8442518c58383702a262e2701d33940daab56b2b008fb051",
	"vm_tpm_disable":     "48026bb9738a7eb192dcc4d67d4f0c0539b61fdd2d2de711ddb32285fc07d58d",
	"vm_tpm_enable":      "99c88339d35147d83bbdfad633ebe920270789cf01e69267fa3a8f7a07d83a13",
	"vm_upgrade_version": "6d88a6a005c63e77cfdeac371f42c8a4ae67a9dbf0120ab4dd52dae72aa22ba5",
}
