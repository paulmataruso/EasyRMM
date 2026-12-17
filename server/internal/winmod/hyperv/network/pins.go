package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "f1c7e39b9cb0387403ecd8932933c7f01a044fa9d89c663b3066429291d275ba",
	"switch_external_create": "90ee454d8a3bbb6de4f4f9a3e126ffefe1a4f8c611628dc5687864979bd77036",
	"switch_external_remove": "24cc1311d08b94091829811967cccb2a5a993be6fe0eb41555a2cbae7107b90e",
	"switch_external_set":    "ad25c4190d29d485b8537f94b02e7ffa396ff538d1cfc4a8a5cd8481986749e4",
	"switch_list":            "83ba91bcb2e9bec28459d888763de91ad1f772e926f8fc403ec88801e046087c",
	"switch_remove":          "4c1f36baa71d973a9d968e4fc665593097755a888856be785a9565fc78b40311",
	"switch_set":             "8c034ec03c54cd5fae1f4b6eeca4a53cd06c143bc77b0f97bc5c442317716110",
	"vm_nic_add":             "745eb9cfcb91e7481ef21d631720f76b1f5be0c4195693e633bd6fcdf97e9781",
	"vm_nic_remove":          "403281a1f70dc758aac9e001210fc1804271244e1932151fae08e33949ec12be",
	"vm_nic_set":             "932feb16f66f8f8977ee5994b5046a8e7aa3a1bf2ae80f4f8630531bc0635652",
}
