package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "1d1977cddceed6829c4eab87c250e743f378b878ddcb0b096f9c2d8dbd5b9b87",
	"checkpoint_create": "30081403d16318d11e8f0cf606e18cd928ff2ffde801c2a593bb2d08405d5e01",
	"checkpoint_delete": "b2e7919e232c0ebf8b5a8308131c81094ef4f567e585f78944ea3d990bb89c7c",
	"checkpoint_list":   "b20ead0a2f15f27099546c82b5ab59f02d21326c40d8fe37e7424b6200341b92",
	"checkpoint_rename": "97b43609861804bd2a0d0bed8710979ba789716e4d7566b49d9e967867f0182a",
}
