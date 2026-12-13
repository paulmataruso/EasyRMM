package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export": "5253e3fc753c8ca35ad230deda281ffed1f2e9081d2f6ef16af1189d0b338c33",
	"import_check":      "3fc14d2db90ad6e9a6843423ddf2e58475a25c9d77c51502d460fc46b30b6f70",
	"vm_export":         "26cd805ec992fe863ca6b72fa1d18c8db13b74bba18ad8b7c81d033f2a6ee913",
	"vm_import":         "0f0b5c2998440c06b6bd6a1fc9d7d24a34037b3e05558264769bf8dbef1217e1",
	"vm_move_storage":   "043d3d18f421bb6c6adf0885bc3f246647d11c9a27f8319fe6091f320da8abba",
}
