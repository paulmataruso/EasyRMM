package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export": "35bd03a47265c9dc1c03f4e89d81aafe36e922747026634d858c2edc3f17112c",
	"import_check":      "9c96ec58b99f4db1564e0e3e281655a317c2722caafb970c5fb6fea0f005c2e7",
	"iso_attach":        "ad78be0aa81cca86af4020fe4f472abc54416bede488caf075408a40dc057bb6",
	"iso_delete":        "296cbec18086cbf4cb69f8199073ddc6db962fc1a5d5a561b5c546e7642f534a",
	"iso_eject":         "34539e8ed66ed655bacef4af1ecdbf60a961a11b66335c88c9be41acb7263043",
	"iso_fetch":         "f05d3e850a8eb19535c494e680674f71b5e7a021fd277a8a86b14291ddb48d31",
	"iso_list":          "3453f995f1e600b17e356a8de915ddd17d0cbf9c55a167da2459936b294a3916",
	"vm_export":         "f90c9f9812cb1a192c4ae1150b6a26d52fb67267930e5c6b761fef1fed97b96b",
	"vm_import":         "cf3f3777fde3f815a62f867e2d0cac38b883c09bddd9e9b1e9e81fbe025ccb93",
	"vm_move_storage":   "22bf312321faac9431200380a52eb3014beee17cde3f18bf016455269f45e6e1",
}
