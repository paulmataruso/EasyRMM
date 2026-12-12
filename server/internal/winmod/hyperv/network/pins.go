package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create": "2c110b8b5e557cd7e00fc33a2c69e86833786a866b1e26f181f14fd1508b2850",
	"switch_list":   "c82d5dea76434aa8383c504bbc52a87629770ff137046ba7e4b3045426933bb0",
	"switch_remove": "5f82adc24acd72e758c8edf22f773a3f22f48369b410c7885123cedda0a93ec0",
	"switch_set":    "07d9bb8fc179a3ee1f399ffbf020d034ba1a41c4b414dc285f4aee0e5306a05f",
	"vm_nic_add":    "d43dfaaf8cb1d6d010445a8c06ae4553ba96ee94d84fe405576e3dad1ef64711",
	"vm_nic_remove": "60cca8485311cff5ea0e522e0c75c6f1b465aec36d581015bdd4df6710a60ecc",
	"vm_nic_set":    "b190b1b9fc05956642774eea763db74d548ac68b51b4b34305778aa3c56d96ce",
}
