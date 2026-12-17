package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "43f589249dca0737413e241dea3543d783bf72380dd5e9a09e2f98b26b0998de",
	"replica_enable":           "ba16c7a8a48c0572901ae727f9eb2d7dda2b90b782970723d5f03dc9ebefa26d",
	"replica_failover_planned": "0cd2648c6b52be9877bd7fd43fe59518730847446ce2fb503eb9293bff666b2e",
	"replica_failover_test":    "268693d4339853d928f54a71fc3a79ba3e7707e3c4f8833a84c6663a6ddb5228",
	"replica_remove":           "62ebe450257d8abbf31eccb28e7a98699d637952b9529f29abbda565cd5aa50d",
	"replica_reverse":          "3683481ed2f7c6f239e5d4c3e6411c8cdb64342374611e02b4bebb37bb881f93",
	"replica_status":           "664009c8d753cf67533b5a80aabedfcf70d6d1e4c140a8cd6b710700d2f09e96",
}
