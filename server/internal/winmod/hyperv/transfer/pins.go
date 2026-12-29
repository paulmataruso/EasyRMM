package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "d1933a1f021d1354c2edb530567311c4a13d5595cf1e9e1a696c1f3bf19040a4",
	"import_check":       "f3bd7c7dc697f4ed1a604213c31f71e8f893c5c9fbad15db2f8c5809aefdbfd2",
	"import_share_check": "21cdca9961217beb2723676d1e319b639990c93483caf8091351c5e01200630d",
	"iso_attach":         "6bc3c439636a84448196feb90aa0558d6d0497c5cb9efa1670d8474ad2ef6745",
	"iso_delete":         "f236d7e6ef51637d0de9fefb813c1ac6f62f1d6555fd897a047e198774acf8e9",
	"iso_eject":          "723385909b1080437bcfcbf0db87e348d68af041e23c552a3be79bd4cfef0fe4",
	"iso_fetch":          "23c5d4a2944dbdd677f8461ec267b511fa90007838aaab1950994d59fd8ba563",
	"iso_list":           "2102e4391cb8a08387f111172d5164653e602a2b896e40a5fb472ab36804c326",
	"vhd_move":           "081c24cb65b58ae2e828e06f2ff17310726e8dbc17ab4ed830ffce27719d632f",
	"vm_export":          "718d70e86640df9f572beb452af6ec3399da726a626d6d35392d3a59a96dc4a3",
	"vm_export_share":    "b9739d1cd25c066b3308a4dde0071cf58350a66d4b560aceb9908e6663e04ca3",
	"vm_import":          "155b20aa1b0aba9fb6a96c1a17fe6736782441212137481608bbe2f47d819555",
	"vm_move_storage":    "e59841c373616840368216a816d560fd40e13ca6ea0dfe0bd439a31d5f4e133a",
}
