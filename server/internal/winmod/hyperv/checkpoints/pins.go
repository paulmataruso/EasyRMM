package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "b74201a5c6f6bebab6fc1e67720e695cc9d7ec4250af80b8df4b6e333278643d",
	"checkpoint_create": "f9536b0a0461598c37745f4c6a29f21f4673b694195a6ac14fa53af70639e9e0",
	"checkpoint_delete": "dc1d255883ad90827257a37da15c834f16f28f34bdb48cbf70052513b1f78ea7",
	"checkpoint_list":   "fd482ea0917c42a0d68a9c1a1bf995ee06623da62f00c39490f4ec00e5e322d8",
	"checkpoint_rename": "bee15d4dad6e7129a0720ee3a7f55cd5e0399bfcf1d5acc26db74d71a362e98b",
}
