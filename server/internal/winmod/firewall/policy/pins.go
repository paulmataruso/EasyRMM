package policy

// pins are the SHA-256 of each embedded script and of the runner file, written by gen.sh (firewall/gen.sh) and
// reviewed with them: a changed script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"policy_apply":    "b3f724061df7e8fe6b4fc0e83df2686f1c81d59930f3101194c3a19c35e78f72",
	"policy_ports":    "17b9b12c8bc75fcbfa51a27a742cc7dfc234fcb376fe9a5d8d85dee3709e6514",
	"policy_preview":  "d4f52776ae5420f15660d58613d6088cde469f8296da046b7e736c4b70f065ae",
	"policy_undo":     "156a041869efff56fb4e54ee35104184f04d2238f2220db569b231f16c7ac795",
	"firewall-revert": "027c893f7cf2bbba7c1df160654d3297daa978a80cd66cbaf84e58dc8ef9715f",
}
