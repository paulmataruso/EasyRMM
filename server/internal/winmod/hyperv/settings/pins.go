package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "583bacce118288eca2da7172dc01c84ec69db9634e8660260c8e959124150024",
	"vm_metering_set":    "c64a00b260e0ec6dd115d6f6713caa3fff92fb1afd9ac63399fb13284df90fc0",
	"vm_set_firmware":    "059d9064544549414ca918c415d059fd9b050278d5459ab2a9fc8b5306ec10c7",
	"vm_set_general":     "f0d8c5d8e9ab2156b22fefb7bf222c3d8560ed58c604a80e9cf7a2a7394f782a",
	"vm_set_memory":      "02cff13cbe84bbb6fb7c4dd8f034e3e49fee7203d5084e54fa25a61d862b2fe7",
	"vm_set_processor":   "ee16988b920c5351f701ead55c6abf1ddc498d1ceb4f860d271c9986602c3707",
	"vm_tpm_disable":     "57f0a8193fda9f9ea219fc5fca0e908dd49d9a4c2e31c8180b6f19b2449075bf",
	"vm_tpm_enable":      "cab864a4d23827913dc6a3f011d8e8212e7c4b63d577aa2276a5049a81a9c116",
	"vm_upgrade_version": "1d72393680aede201a079ca6487501b13c6689d61b629a60845a7200252c29df",
}
