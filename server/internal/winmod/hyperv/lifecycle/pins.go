package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "86ad0fc24e4cac8c39c1d96359697455ee505851906d69cb8f19ac6048d7d661",
	"vm_pause":    "ff8dda24ff706f0b3187d737dac378e2a309b4dd494732a514aefffcc15dc82b",
	"vm_reset":    "ce987fc2fc36432ab1cdec4dbc1e89803739ed686f564f1e474f097bfd9cdd2e",
	"vm_restart":  "61e9f770949cfa8de3cbeadf4f26c187f9cd4bd115376fb5a95dd67a7e70b1f8",
	"vm_resume":   "708187a78009ec8c7cdf2a0c0da61df6dfea50421e8defc4bfd90c4cb4885aef",
	"vm_save":     "9fb9f8a22b5f5bf00cefd7cf57690058a216c64d26809d9bbe7a21d34a96d477",
	"vm_shutdown": "1e9eebfe7ce50e122bd2fa4331a3a3fb3f5affb4eff3c2a22cfd567b3ee10c5a",
	"vm_start":    "466be7c38f5227afd0aaeea674fb0d9730f3ef99da7248857585b0d42f664267",
	"vm_turn_off": "3b29e1a75bb684325fc01b40f3c21579fcc440fe0413752fb496d8a39be00692",
}
