package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "4190f3f559507b3c080d36ce8c42cfe50088bbd1c6b77d0b9479e50d27d7908a",
	"vm_metering_set":    "97579977a4a1671982c2a52fe7a81ae13a07effddb0c979423aa16c3abe8bb21",
	"vm_set_firmware":    "a22ce7cffe8c610010a31188b861b169c56a633163b9786e702de8469b599b78",
	"vm_set_general":     "4a7e89cf87ce4187451c1a82608655d25e28fdecefc8c43abcd52399903beeb7",
	"vm_set_memory":      "e018a6e4ca6319b4793c9a0c485a00fa476ee19fefb15a8d039a15960f56e3d0",
	"vm_set_processor":   "a94da2836b27762f36943bc354c866952180f3208f341869f35ea8c0359bf321",
	"vm_tpm_disable":     "4aa47731821e8927e9b1b76c066c1c9a1969e651d5d94ba7438eda8ea3e87bcb",
	"vm_tpm_enable":      "160342ef6d73851f0bac75871e8e577dd64a6eec77424b1ff19f8a9ab4384a76",
	"vm_upgrade_version": "9ec979405fd81e7cf27cde298a1d3cda6d3eef22dce133ac429125ed8eedda04",
}
