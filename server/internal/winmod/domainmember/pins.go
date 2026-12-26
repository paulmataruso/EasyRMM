package domainmember

// pins are the SHA-256 of each embedded script: a changed script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"trust_repair": "62b68ac98c69300302970f01e319fe53f88d21ad316d0341fe1e04a6b9c9b7ae",
	"trust_test":   "be33c8ab9d33eb5bb8a97ce2f3f14d08242861a33cb49d8925fc9bef3dbfc8e3",
}
