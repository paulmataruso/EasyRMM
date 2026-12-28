package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":          "fe629dd2ab5f3f1f4ef6da679b13362ec6f7f978fd927f375d6068a2bea7bb09",
	"vm_pause":           "ce97cd132663d852cadb8d5b0cbf724b3ed1ba0ce9f8ab6bcc73222a1526f145",
	"vm_remove_old_copy": "2de23e62a1bb578b8f03ed8a245c88db52bdc69f38937de60d58ad63c277110d",
	"vm_reset":           "559f050f25d1c14589bd88ac1843267a1f1c05b117ca049635a0d6eb93443bf4",
	"vm_restart":         "75c0963dae306ef6ab687f61ab1e211150f8783f9d428b11e58faa31c734d631",
	"vm_resume":          "952d61911d0db9d3561b2070dbc7098dabf39c4ac8a58dddd681cd062ca690f3",
	"vm_save":            "8a5439899f3210f96b794b5e2dee17f3b442b74c928968f0f26a77167233483f",
	"vm_shutdown":        "2ddb06f9367117757831bf20fe81d0648e33656b66c4dc7d458a532e02ca529a",
	"vm_start":           "9542ed502cf858044bc31a248ed6963d1ce8147bff4058a4c61873734cd6f1ce",
	"vm_turn_off":        "ca5876351478d23a29847fdd35cf9776531f200d228862865c52b3e55456426e",
}
