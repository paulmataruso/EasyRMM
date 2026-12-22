package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "2741140adaef20f29b57e9db6065be373233a18a54dacbec74ebdd2ccf4226bd",
	"vm_pause":    "0bb1c2f9d88011a660b5035c690fa37f886bc7aedf6477a6f6868e49aa7c3c42",
	"vm_reset":    "5d35700c8a9561f4be34db69b111496667b943f431627a57d2f35e844cead084",
	"vm_restart":  "2455a223a266c1ab2a859c1b56f15e97298c3028bb72543f8e7bb5fbfce146bb",
	"vm_resume":   "267f850efbd43fa8d6658b9adcb7e1dbafb599f8a8c5c0ff689420f811745b8c",
	"vm_save":     "89a3e103fd12b5451fefef32f20d848004f83dd15c447e2c0af5d56f4249cf0d",
	"vm_shutdown": "073b9b8fd5aec133b115743c8ebbe5b78cddf5a42e3ade1c17d4d7317ed31768",
	"vm_start":    "66dd2c9484869e4b894a102fd1042cdbbc090172af5ca6e2885ac65317a890c0",
	"vm_turn_off": "3e80c25c705edfe792518b685972bce60400d5a422b10dae4657014779731ccf",
}
