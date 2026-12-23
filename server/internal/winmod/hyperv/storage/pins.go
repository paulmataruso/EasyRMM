package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "30804b84d0cb7cbed8b79bcdd0e5a29e5be13b4476f78c5c3d04398f73abf736",
	"vhd_convert":    "77077cb04f4e52fd7b4a8e8b8108e80f29ae1b3809f86ad5d96022a5ceefb491",
	"vhd_copy":       "fba501d8bd1e22aa7866c4c0a1d6c061625f1552e1311e2f8f3338673d19eb1b",
	"vhd_create":     "74fd2ffd3252b9d5aa51bb7712eabee802d15213938887d02be5ed96cdcb437d",
	"vhd_delete":     "a88b3667494fd8fb32f47973764c380b593e6713e9d2dc08ace885e3a3950e35",
	"vhd_expand":     "ee8faf982cf66d47c34c88f3d63bddc5e8edeea433b6b2dbad27018d607783fc",
	"vhd_get":        "0e12cb8df8971036367664535a6c01471b6acf9ebcdef52b7b62bfb7fcf19c0a",
	"vhd_list":       "01cf4e09e77b149cf577909914c3d51e4ed06ce7d0b2b2e506e59fd10bef84fa",
	"vhd_merge":      "1e7950ffdcdb6094656fabe094061fc7ec6e2f39f351dfdc1950af955440a445",
	"vhd_shrink":     "3eaacbe36211687776438f9bd4cc00e59b2c41c80e70ddc2e60fa556aef1256e",
	"vm_disk_attach": "1c793fda1e86b4356e2eb948b8ed39ff56f5cddecf90b22e0d4d5469dbc00e6c",
	"vm_disk_detach": "d8600823d3e32bf84a15e419d6a7d20dd1aef234addee285c0d69d7d8b02ed43",
	"vm_dvd_set":     "bfb3a464c09f3ef7d0ccd57d2e5027ee10a14a3c66ea250c5abdde62304a7b6b",
}
