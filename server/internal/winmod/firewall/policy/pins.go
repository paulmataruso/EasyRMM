package policy

// pins are the SHA-256 of each embedded script and of the runner file, written by gen.sh (firewall/gen.sh) and
// reviewed with them: a changed script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"policy_apply":    "04eb348c72207dee08bfb4ad2b3672fdea045607f3622da65dc26bda277ee70f",
	"policy_ports":    "48f8998a45e1db314f903df9f4a57b1ec043c66a06e1145ca34078ebb66ec54d",
	"policy_preview":  "4726c04fcb46f7ab4fd335b62ef670b4ace6ecca91e9eb8ce9ed812a84941c7f",
	"policy_undo":     "4e22db57ef301eb17626b06dbb53d3419c1b66ce0a24d13830ec061791aecb97",
	"firewall-revert": "1f035a0a9c49d9e9e7569255364b44460f41acead65f4554bec46cc7d1015100",
}
