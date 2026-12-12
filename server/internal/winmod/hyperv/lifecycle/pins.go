package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "c309765eb509e50b5f2cf850c4cd5e9cfffab358a0eec000601759118821b3a7",
	"vm_pause":    "54e46f150e2cc49355d5c236457b2c2ffb9653c93c9c4dcf56911a18a69257e3",
	"vm_reset":    "de42bcf5ab9f1517302b2179d435c76a35d8ffea2fa35a8a7996227c9ec3dcda",
	"vm_restart":  "7256c49646f75669fe9add30cef840b06a6a42e0bb4e6656e77533e2da8a6491",
	"vm_resume":   "c875758021bccf7e25e78b54741ba020e732b9232bbd4bbd28c7216ce48fabf2",
	"vm_save":     "bedfa20328f30cce2ad62515ed431624c348cbab1920ecaa700c4ede59bf87c7",
	"vm_shutdown": "607cb056380b4508ce80c289f516fa3a5241f35feaa5c4dc61c97479feb614aa",
	"vm_start":    "f85fcde990e15a3008bd6b89a84a1b5c0f4c690b120a49b36aa360457070e04b",
	"vm_turn_off": "6221071eb3e86f822e9f490e56cee8f566d1771b7b847d816c2027e6c484ee55",
}
