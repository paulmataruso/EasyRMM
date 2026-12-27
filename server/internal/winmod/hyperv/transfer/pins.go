package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "95a7b306a2cfb4039fabcf152a85d2a4f92eefa2765fc0bbcd995392ceb2d895",
	"import_check":       "de306e553a33e16d1f27ee57a57a02e9d3d22f1d5212c88eeac1aa770366e8b1",
	"import_share_check": "e32689c46e48d1e89eddfaef5e5e6ba8a24bc51b312809765f741a8c7f7659c2",
	"iso_attach":         "dcd8cfc42ad36a9f45ed5307666edb975d9c6c63dd57931a88e936ea9fb3462b",
	"iso_delete":         "effea3bf6362f860c1b5a573072b8ed2fe31879a08d670c0f65828d39cfba7c4",
	"iso_eject":          "5a309201a2339dd3b5a3eb6557e319e16b79c503a72d2b05c1c36ec3402584b5",
	"iso_fetch":          "f7267d754a75a7729bb99f95c85931c56133763c0d4516865f3de0d8d2ef3bfb",
	"iso_list":           "899e911df9e25b4041201386a42cb7d770a30a41f62a143ca181d820540607dc",
	"vhd_move":           "701906afaa47c57619f491dfe9e7fbc3d1d23848e04e2843df5f632d2de46415",
	"vm_export":          "e1c04549a8f58a8722bc81110f8d675fcd8c7550a86e26c0edc1e6c676172b42",
	"vm_export_share":    "66a06402c5450abd3f992429d59b9681adc57165fcd6ab83fbc2000bd6ade763",
	"vm_import":          "a7a6a35e470515aa6ab4113f9cbd226d6c303c66d99cd74047909be20e4c0994",
	"vm_move_storage":    "d03db4d4f900c6abe4010ee1e58a5aa8f1b16885811977df5d5696019ec705e0",
}
