package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "f836b5b10202ebe7636167ddbbf8f42a684b669518040fdb6ec952e093326062",
	"switch_external_create": "ecdbc9e4a6d1e93c3949faac87213a466fe9403ad1a855bfbf3d684d53b5becb",
	"switch_external_remove": "b513be7f6e2824c7292794d6a8e68821918a5b3d47df33b88bba583ead383f23",
	"switch_external_set":    "ef0e4c03dc5c2896b8651da01b56ab2795e9a02d48501f1574b40f9325bb51e9",
	"switch_list":            "9576be51cd8ab0850652c718cbca39589ee073388aff668691eb003952f812a3",
	"switch_remove":          "150961cde1d3ee97c610502247691eadec14f7f7c5a72454d5dcac23684d6063",
	"switch_set":             "86edf4607994f360224baede6ec6bca7a24bffde36765b5fa0e92cab7f534bf5",
	"vm_nic_add":             "6197b7a4f6d0908394d6af939eb1175d41c7ef8ef2bde2d94197bddfb14d6766",
	"vm_nic_remove":          "f239d0915dd96b5918c22046923738c8d43a0e536275800b9daaa150b7de6356",
	"vm_nic_set":             "a3991a5ea88abf43b0fd902509a03f42d32a8be79de91c2b624c29a15b0bba43",
}
