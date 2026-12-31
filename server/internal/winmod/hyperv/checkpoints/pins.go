package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "202051ba0730b9dcf3e5e28f43db3b9f3c288b7e61f8f772ce7dc85746476326",
	"checkpoint_create": "d7b4fa72f452c961e7c42d3c8efb92a459f3924964ec45e9ea27e88e38643c38",
	"checkpoint_delete": "3fac23ed806df8ea7ac9dfb2addc5395299b2403963b11870230d4545be84101",
	"checkpoint_list":   "d9c03b988c93caa39e8073264bbfa8e8efcce0cf34a4f99c7013b3841f0da584",
	"checkpoint_rename": "2f6da042f7ecbfa454a462db0e244852263e76014d04029867724228a1c72119",
}
