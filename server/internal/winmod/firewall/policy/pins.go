package policy

// pins are the SHA-256 of each embedded script and of the runner file, written by gen.sh (firewall/gen.sh) and
// reviewed with them: a changed script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"policy_apply":    "bf0c64c35b7ca1c776740c12f045e6590c4660005c66d3ae8a568963d7f68f2c",
	"policy_ports":    "5302e9b5747c5b57af91bdde318aa269172e1b33c7ca39cfcd639e81e1bfad41",
	"policy_preview":  "11043145dba641e46afb7a4c09d7b1330bd2973f97a94e3840e2b9c7ee4c7e35",
	"policy_undo":     "33d15af9b58850e8b0b968582f7e0f1f2bbdc5427787b77f6fb57ee6d631b149",
	"firewall-revert": "cb0a74aa9256e4e3d3aca0df37d5b82593bd21c73d85a9ffe89d68fd444c1bd3",
}
