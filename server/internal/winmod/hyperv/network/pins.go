package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "f1c7e39b9cb0387403ecd8932933c7f01a044fa9d89c663b3066429291d275ba",
	"switch_external_create": "256d9d21fe30421553ecf92124ced2d414be6a923e13d8ecd1fb2782a24066c9",
	"switch_external_remove": "5481bbb13efe262067dcc1d316d44a6274c1c2357bd86fd033838ceeb1876628",
	"switch_external_set":    "e53beab1f1047f7595c07546d5e71a9f65f6eb4aab9e745f2823a6f561050b45",
	"switch_list":            "83ba91bcb2e9bec28459d888763de91ad1f772e926f8fc403ec88801e046087c",
	"switch_remove":          "4c1f36baa71d973a9d968e4fc665593097755a888856be785a9565fc78b40311",
	"switch_set":             "8c034ec03c54cd5fae1f4b6eeca4a53cd06c143bc77b0f97bc5c442317716110",
	"vm_nic_add":             "745eb9cfcb91e7481ef21d631720f76b1f5be0c4195693e633bd6fcdf97e9781",
	"vm_nic_remove":          "403281a1f70dc758aac9e001210fc1804271244e1932151fae08e33949ec12be",
	"vm_nic_set":             "932feb16f66f8f8977ee5994b5046a8e7aa3a1bf2ae80f4f8630531bc0635652",
}
