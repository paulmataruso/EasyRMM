package policy

// pins are the SHA-256 of each embedded script and of the runner file, written by gen.sh (firewall/gen.sh) and
// reviewed with them: a changed script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"policy_apply":    "7147bae22267f9f639612c4ef0ec6dfed37c40500e48564b0a1253ef437db494",
	"policy_ports":    "06142fc7a04c0e2151cb91ed13e429fef1424eb992b10d4fc6b549f4cb689852",
	"policy_preview":  "a64cca03394206a48f0f2c6c8251aa49d6461b0fa1f16f1def8062ebc30db06b",
	"policy_undo":     "88e8deb01e4357a0847458f2da926ad95d6b36cdb5fdcab9abbfd65045ffb887",
	"firewall-revert": "027c893f7cf2bbba7c1df160654d3297daa978a80cd66cbaf84e58dc8ef9715f",
}
