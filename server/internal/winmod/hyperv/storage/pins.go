package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "1c286dbf8480371705b10d02c81d1ffd6a610eb9832ceab85574dc391892a463",
	"vhd_convert":    "ea4a53502a052cc5a09cd7019ba08062e75d8c615fd23761fb28046ea3acbb92",
	"vhd_copy":       "d693a77b66e2e53ed7c29052ba289d4c5abb49bbf13243b4e8625c98db631d14",
	"vhd_create":     "dfe341236db6362816302bbd47703d00559e77143a61629fc94e80a713d9c1ef",
	"vhd_delete":     "141686699c0788fb94430a6e3630b7fc287ee24e7986056b45f3b969b41409f4",
	"vhd_expand":     "bcd7477a72ccb481aeb9c4163f21dbe50d15e42e96533932d6a726a4521cbea4",
	"vhd_get":        "3e6050c0b6349977b0525ed4401afdecff4291774e384b8737f5a245aa1925b4",
	"vhd_list":       "fdbd970f3f83ff32f88a4d436459ab7e0915eea9efc996b1455a0ab276e672bc",
	"vhd_merge":      "487d478d0fb414503bf2ec426298e2f112109e51dc8f352dba0d709a9f529e97",
	"vhd_shrink":     "561c3d69dc0832e7090672cec21ae016725409176009a7924a6ed0f2c95af2ba",
	"vm_disk_attach": "8d7df5375ebe2fae3169b36492fcbc629515eda36c84e0427f10e5243eaa99a9",
	"vm_disk_detach": "c7f8dc9909684e977503bb185fca00d5d5fbfd090c9778af6d6bf8c81a0a13a8",
	"vm_dvd_set":     "75071b51f555fab104dceb5f275724e4a727461847854078d1032c02183bfec4",
}
