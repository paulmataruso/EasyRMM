package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "efa52032d31a29ca7d0c8909ed32b5f941c37f5867c2ba09e8114cd84e8089d7",
	"import_check":       "1219690253382fdd5a44274769ae38116f60d2082dbc2aa87eef26194dc0d204",
	"import_share_check": "b118f026144deb01e4aa0ade6603887d619e540dbbff9b144df7c112af019f14",
	"iso_attach":         "58c044d58528f1b913167b0c8a573bb5c29b2f268342e99cb15c6c0ac906e339",
	"iso_delete":         "d25a94f38cd8aa658001c1b109a2b95538134916397e41a0f88a0438919d120c",
	"iso_eject":          "fd7e5bdfd11182c4881df438880cdf186b77976f2f1e1b68f1238ababeba124c",
	"iso_fetch":          "f3f2f36c33ef3bdf4722069e7a0258a16540c07d2d51ff4e5ad1bbbbcae2a9dc",
	"iso_list":           "32eda1137089079e49c61ca7d4f40d721d9239183efbb48fdd5c2654f2213a2d",
	"vhd_move":           "ffbb96721ab5d0b837091d03c39bec13467d67e4474230625a28e6ca900a78c5",
	"vm_export":          "5cdb957b7ce42d12199405fd4ab4e37d207e4105f8817cc89e9f0a405ee2cca5",
	"vm_export_share":    "f1b3532d6015659c16efe0afe191250e19745adc83b1f22bd205851122f51df7",
	"vm_import":          "d8ab69b2801f109e8ea0d140ad0ddcf0c91fe716d3b2807b4c4d111a3465224e",
	"vm_move_storage":    "b9eeca98f4e33e7303b834b13256a15a7cfac7c2bc4d282af881ebd9af5a4911",
}
