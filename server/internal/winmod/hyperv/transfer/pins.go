package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export": "b3f2e79f6230fe9f75c7c75472539220886148737d79d69e8848febd1cc92a5b",
	"import_check":      "95e638a6b07c8ea8bd8ceac03c82f8de27e414719ba9f66ffa0a695f3cdfab1d",
	"iso_attach":        "92ba3f0cad6dcc396d1d1337449a1b11c3e479bff3bde35aa931b3bcaae2ff8d",
	"iso_delete":        "a119eacc268ccd90ede8056a69c0165e9548e7d266ecd1d9e33e58f173818733",
	"iso_eject":         "681c0bb858a2e5bec17891c974156024c8a0f7c32ca75d0ad441a3fb9bfc43a3",
	"iso_fetch":         "e43d9730a3479d706b924191c9b6e047b14f59719d8d6c05397e94c05ff1fbf6",
	"iso_list":          "59c8e68bf8211cdaaa84d1ab92459d188144231a8ec38c18e848d8bca28e0533",
	"vm_export":         "35543984ba1af28bb301a6b0c119d66b4e024bdb275ea7f04e464fc0ed2de6a5",
	"vm_import":         "30d99e8b90d058356d7de633887a2276c2ca9427d61ed7ce7b072e6043e91ee2",
	"vm_move_storage":   "0c5b17b903f575a9b2d811dac7bbf91e8441cfc673a316912c3f435e5618b026",
}
