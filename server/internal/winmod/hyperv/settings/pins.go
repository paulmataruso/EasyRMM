package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "f0103fdfe84315ec49500882a57af95237113b3f29a2ed593c5693ff60c45d9c",
	"vm_metering_set":    "0a013de39f10dacfcb15daa7ac229b0437106ba93128e719eb904c2c6dbcda99",
	"vm_set_firmware":    "ea7c391e51f6fe7b7d5450d65037bfec99bd3ec0d076818a42b46a848252d8b1",
	"vm_set_general":     "9ff24a645ca1b29d4bfd61e7abd2b98b735056e2d468b3a8e3ac84fe25269b26",
	"vm_set_memory":      "fc82929d5ffa082c69cc87561e8259a88a4f32842b88484dc6b8da3cef20558e",
	"vm_set_processor":   "9fb4487e68096bf4b6ee288a1cbdde8b238648827b5e59b7c8293cea4fce81db",
	"vm_tpm_disable":     "842705b54e409397992106c8f5349a4634a5087cd538149e4ba57e562159555d",
	"vm_tpm_enable":      "f08b2273f70c1a8eb60b4c8ae2b8ced21713b56b8ac5c1d559cf4f5fa8f7e79e",
	"vm_upgrade_version": "517918b7b92b642dc844c8294b0b83834d2d6ac563d4d1b9b868c7600b2081ce",
}
