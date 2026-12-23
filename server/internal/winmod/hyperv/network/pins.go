package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "95780ff42bd94070d93405560d52eae5f3a716e6de2cd8ec18298b8c715ec814",
	"switch_external_create": "7f98df58878f621acbe1692da52ca111d62954ff186c6f6ff8049af6e1396da8",
	"switch_external_remove": "0f39a3692346becd2cc5eb70565205f8ad33c3b2e46e2da98eab307120e2b8a0",
	"switch_external_set":    "be07541165a9ea0541990f2ae776154599c86aa92436bec73a9a0d315d7667c1",
	"switch_list":            "cef397c902fc1e6f0cbf78fa59036a6d5cc05e982216cde5399a721a75623fae",
	"switch_remove":          "bfe7b045b8ca9e39c0d80f76e8cdb48f0c47b88b8f90b1ba618d720ee8a557a3",
	"switch_set":             "fb50a538325954b99d6586e6cafe9f2a39de5602c2ef872810d99a694578aebe",
	"vm_nic_add":             "5acb928ded77bb4e5648b939c61b0650e475dd12c151dc112500ecea6158612e",
	"vm_nic_remove":          "dcde57badbce1f10b73030f720443027894b452855892155a0b2e50106a59a47",
	"vm_nic_set":             "406e56c8e103e983363741d69c64d300539271e3765ffbacc8d93e20527be8b7",
}
