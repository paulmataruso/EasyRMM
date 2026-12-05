package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "8fe2de59d299cfb91b3f05833f6d68e28ae074fdf0863120de7e3631c925f096",
	"vm_pause":    "706ef3cd5300341c04855292add07c4f3280d1f7e35bea434a57a31ddd98fd28",
	"vm_reset":    "4751df8e8c073eec7472c3ed452be402de5a9bb11cd12b1ea8de44af6659d9ce",
	"vm_restart":  "61dccdb50ad8c8bdae4929414254140ca88ef572ed1f4935b56b06860565daec",
	"vm_resume":   "c979a0f4f84e865231b01360368df2d212e66006232b1051a5c29372206a5eb8",
	"vm_save":     "04aefcdf8f207c340083e588dcfe137000af30a4f936fb2af5997f235c4e7b05",
	"vm_shutdown": "0add09de4eb744ebd1c3e8b7d8f30d2972050bf07d3e47b317bba081c93ec010",
	"vm_start":    "0d6e16c6bdb1f2604f7872e48fa15fb05c5a9f058c5d3705b2dd3754c32b977b",
	"vm_turn_off": "40057cd85b065310b00c0e9a36f5b98c44c2c8ecafb50b68c06b69bfe9bc6241",
}
