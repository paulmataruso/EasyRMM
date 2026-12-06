package policy

// pins are the SHA-256 of each embedded script and of the runner file, written by gen.sh (firewall/gen.sh) and
// reviewed with them: a changed script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"policy_apply":    "e65af95c84342b5f81cee7e1bccc574d856c3632b03dbfc91a87973c5921ce91",
	"policy_ports":    "2ed0247ae9ea7b78e8b469bd00e8609efe210aed0b28db248ba5c365e92ed8f9",
	"policy_preview":  "ded93c46685d0e35025328dc51ea57a3a4b09984c9a957b8dfb7ac766153531d",
	"policy_undo":     "3aaf35c37f31844db70649388fe497ea471bcd1c23b6f264ad1ad9d7132c73a2",
	"firewall-revert": "f35a26c9bb0e1ccc0c0560b9fe79516cb5ddb0876f78f54283916c41f564ee86",
}
