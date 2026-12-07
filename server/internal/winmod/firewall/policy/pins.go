package policy

// pins are the SHA-256 of each embedded script and of the runner file, written by gen.sh (firewall/gen.sh) and
// reviewed with them: a changed script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"policy_apply":    "45610b2a7d9d6c16ac538e0346ec91b5f90d61e501fb821be76666ca74824a1d",
	"policy_ports":    "7e2099d8ba046d0f28a913963ecc84886a224b023eeb81f9143ffa6f8e67da28",
	"policy_preview":  "4636552e1c53cb9ed492579d8799359a1650e207943a74375312e833d613a2b7",
	"policy_undo":     "6b816b14ef5910f3624f5e694d4ba148a9f06e64400118e9ebc9be7d927cd099",
	"firewall-revert": "027c893f7cf2bbba7c1df160654d3297daa978a80cd66cbaf84e58dc8ef9715f",
}
