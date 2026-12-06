package policy

// pins are the SHA-256 of each embedded script and of the runner file, written by gen.sh (firewall/gen.sh) and
// reviewed with them: a changed script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"policy_apply":    "6a8e12506a058ec719f2a875da5214701bd1f5db6ed279d1099adf0e534e7cfe",
	"policy_ports":    "d5b3035e8a521ee29e224f3ee030dee1dd7884b1e98dc136d5f2242cb68d3489",
	"policy_preview":  "94535b107a9cdd1d3a24bc6641e392d0c350a9b0d8c17e54f993407f2363837f",
	"policy_undo":     "c37434dd23189f1ba09d0b7b6680efff749e9ca6590d282a9456f47cf4b472c5",
	"firewall-revert": "869294fc960207a255d64f9ace0de46abb978c496d812a3aab3f1220615959a7",
}
