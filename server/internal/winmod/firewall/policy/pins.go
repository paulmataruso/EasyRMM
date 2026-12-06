package policy

// pins are the SHA-256 of each embedded script and of the runner file, written by gen.sh (firewall/gen.sh) and
// reviewed with them: a changed script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"policy_apply":    "ce4ebb4e71a7554ae017dbbc93f70b8d57247235610134757cae55de0d54a167",
	"policy_ports":    "a8399d3660e888b0a9614495b5376ad5e4555451817bcc1e75c489ee337a9913",
	"policy_preview":  "f9d0c12a49379a8fcc6fdd550ada1dc47a0e60c43a2f1ce0477689875962bd5b",
	"policy_undo":     "a3c4a351ea4df9c24c4617a5afe2a4bb0402f0cd3949155a44d60ad856a1d51d",
	"firewall-revert": "66e8663a69e1771ead36f8f7f35ec68b3a758f597e7417a06951ca39ceb10877",
}
