package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "6df5ba0a93d331af936ebcf18891bbf24a195861faed91e638d38d7d0d337dc2",
	"import_check":       "f9b2a7ab5773ece1ede7c4def1a5520344a9202a6b6c4886f4f55f6c5c1464cb",
	"import_share_check": "e5875d09ac928a7cb94bb89aede924b477e044ea481192fbef7d82ebdc09df94",
	"iso_attach":         "71e8448cd2d2326ac08f59414ac75728cd4563ba7d92d098338f9e658ae2e455",
	"iso_delete":         "e1aaabb1010e9dc5914e790e7ae026d906e62a086b189611fd8ce6ad8b638e28",
	"iso_eject":          "114ac9ea49f4513b58cbbea6fbc77872309c89d38f275118db00d1fcf4387e0a",
	"iso_fetch":          "61fb605391bc177d972fd0ed2004a3a9b25d852847001c66e610b75a5c1a645b",
	"iso_list":           "a539771a676bac5a8284ffe3e02a7cc385dd34920fd73d70fce4379e0604c6a1",
	"vhd_move":           "8f1a913ff295a57b2fcd9b5fc2dca6c58597de8e8303015a230876030e844130",
	"vm_export":          "cabe2520ba0e67bb1e31f9b4fc224a676a7d1297b60322a7dc55dbf57c06bf10",
	"vm_export_share":    "017bdd9834d12cd2e1819d3492c021b30fdeb5fa13f7efaf1169286dd28d44e9",
	"vm_import":          "9dd04ab42d8dbfe40974237892a85142c51becd78c3bb36ea8bd29720541ac43",
	"vm_move_storage":    "998eddc670bcdb84ec828e182c856fd472472d979beafa5813783747ec9f674d",
}
