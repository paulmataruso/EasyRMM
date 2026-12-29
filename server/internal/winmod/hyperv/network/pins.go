package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "f8fee2aefb854f6cff5881e1395dcd2d4638087876708a58203c9a0d082c9b5f",
	"switch_external_create": "cfa1c67aa9c62987ffb1210919cfbb38938ae805d887f51df85a56d0939df746",
	"switch_external_remove": "06e03b40a881b7dd84a819870c939a2069de817b07e0a424aefa9fe042ae92e0",
	"switch_external_set":    "b18382c3f33c270032a65114acad61b2a43bba1466b0bf289bd3581c09f13943",
	"switch_list":            "0b351eb7e7ed1afb6cdfc7d562041ee801c33c4962b606ba8bddfdc9ca714709",
	"switch_remove":          "cb780f51aa87405adaf42821de37039da612b224cc442bdf0e7aa2ae47b7b100",
	"switch_set":             "31cc430196d90843d838ba7ad563278f78b26079d3b77ead9544d84a8e489cbd",
	"vm_nic_add":             "2f1981975b56617316e793e52a2b98e8bcc67dce055ba9eb1a4b8d1dd9ffd8ff",
	"vm_nic_remove":          "a354c668efe12567e49b06664660b931d8b00b1613ae60015c524aeac9746c68",
	"vm_nic_set":             "5c65ca8e4254bdb53e0ab265964f0fe265b105cdca2f04d248fbb4a49b34e768",
}
