package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "9df0175b28a86775134d929a8147873912cb2882bbc020e2e0651f4add1f957c",
	"vhd_convert":    "28f8d1eacc03f1f5828d14624935d77c5a2bd4f97e9b19b8e0b6948b122285e2",
	"vhd_copy":       "59ac165427e848a16992dc1a5dc331f9a6e3596a345448d9115ecbec1f78d2a5",
	"vhd_create":     "e8c84956a9810c095dfc21236d8505d97fb60f7eb6cafda496032863167eed4d",
	"vhd_delete":     "a88b3667494fd8fb32f47973764c380b593e6713e9d2dc08ace885e3a3950e35",
	"vhd_expand":     "855adff2855117ec58494e8232c636dfac5b2381758f43c12cfae56e19ddf24b",
	"vhd_get":        "0e12cb8df8971036367664535a6c01471b6acf9ebcdef52b7b62bfb7fcf19c0a",
	"vhd_list":       "01cf4e09e77b149cf577909914c3d51e4ed06ce7d0b2b2e506e59fd10bef84fa",
	"vhd_merge":      "3c51c9bfa8cd4e7558574af03216cf353f2f8c5006d5714829bbdfe2e37d1a02",
	"vhd_shrink":     "fe8e349a72cda64e2c09b29a6ec7c3eadc9830e2ceb7618eceb91be4c1ca7795",
	"vm_disk_attach": "1c793fda1e86b4356e2eb948b8ed39ff56f5cddecf90b22e0d4d5469dbc00e6c",
	"vm_disk_detach": "d8600823d3e32bf84a15e419d6a7d20dd1aef234addee285c0d69d7d8b02ed43",
	"vm_dvd_set":     "bfb3a464c09f3ef7d0ccd57d2e5027ee10a14a3c66ea250c5abdde62304a7b6b",
}
