package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export": "e1e61a44da465e2af84ca7895f0c5c0011afd7e0571ef864c4fe8bf34df19ff3",
	"import_check":      "cfc980ff16fedb77e6fc6e1c0000c6b1c455024d92d0efd4d3c6f2feb514714c",
	"iso_attach":        "e5c8802115992238d51f67fe21895e30f08cf124615d75c2201669345f993f87",
	"iso_delete":        "f2e7dc9e81117ca8da6afef7dedfc3ee9b49c42dc569b01a650c7cb40e8ba9cd",
	"iso_eject":         "4ba8753b70e8c1080e32942d94131bea873221360cf9fcdfc392b2b59c10ad54",
	"iso_fetch":         "cd9fa0214101af4731d2dd0e8a96f9df9602ca36268bdcba71be5e2e1fab3822",
	"iso_list":          "e486aa37aa710eed77c5dcc644a55b810acb49efdbbd8ae45e99a3aa71eb2355",
	"vhd_move":          "b062213c50c57a20b9fef95e3656b929d84f9da0aedda9230584c3acfa128c80",
	"vm_export":         "20c69dde2456347cdacb229051517ea18d66cfdb919be8118785b436c89efd57",
	"vm_import":         "cb6416b5bfe428b64012f7f87324c70734b459f9fe3850b9a897712f8af5eb83",
	"vm_move_storage":   "278163e927561fa120e72c956372722c24df9f0f674049a431d5a721d63316fa",
}
