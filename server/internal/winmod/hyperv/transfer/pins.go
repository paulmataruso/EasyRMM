package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "5b2a3fc1241a93eb8dce994bcf1b32ff2b475289d00678d782fe4a8c946a9c6f",
	"import_check":       "011a8f7f4942d3e62188cfce1a89c56fd1d3a9c62214e877b2bf505edd8ef206",
	"import_share_check": "bcc01a2a083f76c143c3604423c3c9c5a1aaaae197e55f78172c3f18f2760c27",
	"iso_attach":         "c947192ae5261308e2a6d48b5cbafdca3add1972089afc9a3220dc7cd279f042",
	"iso_delete":         "072d9865b8049a432348da8e85efde45adf27cb4bf2ce9542fd5bae2d358dc7b",
	"iso_eject":          "bd136ff6534e178d4184ef96badaf2b9a5d6804e00aa0f20c7d8d908db0539c0",
	"iso_fetch":          "39569370301949561e16165206d151ab4c44cf0a36b6ac6117ba467dc635054c",
	"iso_list":           "abc902199cfc7ca98846ec9e98706567ab2a618d7b5783f13e899b9a3258fcd2",
	"vhd_move":           "aeb439519fe01b6ba9a051c80699560ce474d3aeda5adc0385d5fdd698761cee",
	"vm_export":          "3f3742cd089d3b63c12ac14aa749714a99754e709f28fb1e17e75353e5b67fb8",
	"vm_export_share":    "6d541567fddf3c69a33d1e8e62732e7d9169dcbd4efe628e49f9a65c879a294f",
	"vm_import":          "05694a447cacb2bea7c43ff46b7199e535816ea49b7cc0da9bd7786f7131740b",
	"vm_move_storage":    "8158797488d2e68d1001a8b8449ea509d2c1a57b35436143307e7e690020aa89",
}
