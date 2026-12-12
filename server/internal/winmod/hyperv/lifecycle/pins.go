package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "d5e5cd6c72c01d63dbe4674c324bd9d1f86e3533de6170121fc7d3a0029d8188",
	"vm_pause":    "61c0ffb14e6517ed2074960ce4390f0272af2068be45a528a12f0cd7c5b031f7",
	"vm_reset":    "0dfc3a7e3d6471491331be0f1dfdc772c1154daf6c9a101f9a1d76790b955807",
	"vm_restart":  "f74aa5034600d682206809a6075c65846d055f0704923de5b1ec333ac5d37dbb",
	"vm_resume":   "d1edd8425e1bbe60a3b7e05ee02bc1324cfa9b58aa832e1f27422635d9b954eb",
	"vm_save":     "a85fc2299a632fbb63a1859b97f1a954fbceb789ca95c4334c7f9bcbcc91a14e",
	"vm_shutdown": "800e754fb4825fdac2c40be823b02b819a5589c13f5a9525e52da2034eca5250",
	"vm_start":    "1ddb22a242aca5022fb57eda2eaf074d7c72250b7b04452e14ed4acd83fce25f",
	"vm_turn_off": "209eaf2ae99e765cce358e7d3c291de5bf3c0925a52f6a6d0e577b082749c492",
}
