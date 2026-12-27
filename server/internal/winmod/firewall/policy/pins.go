package policy

// pins are the SHA-256 of each embedded script and of the runner file, written by gen.sh (firewall/gen.sh) and
// reviewed with them: a changed script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"policy_apply":    "5895859c10f2d7f840fdc9b76ccf0c33228b37424c2ae0c825d9596f0853c430",
	"policy_ports":    "439432522f4fe23cd1c56cbbee9d29f155492cf30c1a2ba80c392cd181b7054e",
	"policy_preview":  "27ca51886c0ce3a7ba28b575ae633ab881ee32e1a0d15b4dface2b288ae97ef3",
	"policy_undo":     "c57c7aba3eb7ce5a1dd702b2949088ca6dfa0eaca6640a94c04bf9dd84754a5f",
	"firewall-revert": "b2b52d10439513861b55dd1ef2c7e4d61eef247c98ac937467325686e70b6e81",
}
