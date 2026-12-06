package policy

// pins are the SHA-256 of each embedded script and of the runner file, written by gen.sh (firewall/gen.sh) and
// reviewed with them: a changed script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"change_keep":     "1adf59776ad8a24ad5bfd86d8bbcba885569fea981acd6e32ef3158dfe06d6e0",
	"change_revert":   "d5a97ebfceeef5e5c209b91f0807077affbb3bda8c20bfec46fe0118971a1a1f",
	"policy_apply":    "4d46f7e41127a60bb140ee5e76a37b567f749f6b8e6a6055904a1c827a3e070a",
	"policy_ports":    "be6559d689ec625dd85613b5b296449c9a916d0c6cd3e7675d7e20e772e496a4",
	"policy_preview":  "88f00845e6933e2656ceeda6c29fd943c2c7ea3833256718da21cc5feaffff57",
	"policy_status":   "22db160cb51aa82b1f9afe960800bbd7965397b2f1cb068636a1b243f268786a",
	"policy_undo":     "c95f4839ead2c79fd80e25f8407351984d350d1ba6858a088019fd47deed04aa",
	"firewall-revert": "92087cccc2bf9a7291bf00f3ae79ff0bd3a593ba067f812b1f3f415a4481d8a2",
}
