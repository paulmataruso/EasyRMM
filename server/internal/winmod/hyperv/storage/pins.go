package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "43293d56db2dba2145f03cfdbc3715c8823a4a5b2fe725d8b984db567b27f7b3",
	"vhd_convert":    "e9858d4517cda4eb5bdf457334927a96e26c7352423801a0b48f6037fef52176",
	"vhd_copy":       "a7751a9fa7bf2623665047d7b43e5027bcbefee9face6cc17d1587a88e9fa470",
	"vhd_create":     "806ee95fad0b7299a4f31f38a132818576fd3d55ef535516adabd9017f851d28",
	"vhd_delete":     "9ae61de58737698795bc980cfae3d6d7bbb897ee92fdf3a37539d71804405ce2",
	"vhd_expand":     "8f641d6e08195bcf077ee3112687c417e16540ea92dfd253f615ed33b520d4d7",
	"vhd_get":        "1db4a09d251725098250a05dea30171fe12c6cbe5011a6ff001b8488469e7f8e",
	"vhd_list":       "9461e6d6c9467aee994443d5dd47da7e5e32ef7805833e0e2a3a1815e8632e6a",
	"vhd_merge":      "6988e1ae7e9b820c836a1856ff2ada92f463b230dae0369d23329d309a7da238",
	"vhd_shrink":     "0afcdba42da12f255ec2c1ad91f936f3222fec0d2d48685e9d32d8eb094a79bb",
	"vm_disk_attach": "f03512026364efac7529b1cab360fca3561c47cd6fdf4844775ba027ee78cebb",
	"vm_disk_detach": "cbc17a36cb2b3c4c2b3db0a21a67a4449cd6e72efbd3416cecb79ffdffb52903",
	"vm_dvd_set":     "39a97e27756dea6c10799873a9299ef49d24370d6b182e59774e8e16ecfe30d0",
}
