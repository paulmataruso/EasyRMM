package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":          "cfc2cb7caf8d3c28fce367ae316455c5af2cc7c8a0f8c02214686ba1df5b4c4d",
	"vm_pause":           "826f104b0621291281b0b44cb840c82e4f75829f3511f921f089b5b88903e4b1",
	"vm_remove_old_copy": "3b444463cc35a1736574bb6bccbb905067fe1f06918f3c740ddebe8fc0a6b02a",
	"vm_reset":           "f86e4573a44717154f091ba2dd5c21ea33eac0d8040c2c4a7ebca1924d6c46a1",
	"vm_restart":         "767a45cc252ad78dd1fadf3a744aaf0bcc7aee643b28c8d50e3520ddfdb5946a",
	"vm_resume":          "78dcfb5808274882ee260679488f1a1990fac5604a15169aa8abcef5ca2cde35",
	"vm_save":            "b7aa852ee4a352b01f25a2f1232b284dec2080c3462d74272b542952e1d6fc87",
	"vm_shutdown":        "5fe4d52539ed806ac78c564c4f024b49d6dc297d8115f082bde49545f4d08d8f",
	"vm_start":           "efb43ef0a4acd741b5bedc6b5428c3cccc1568d406e572caf5defc64788c4c57",
	"vm_turn_off":        "c5549752a7032d53a9b64d15869181efdcadc5e5ae43aeec1d2fb14eca027b98",
}
