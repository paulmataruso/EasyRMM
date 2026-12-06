package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "4927763d38746bb27001ffc36da07808499dba1793148dd129b2c4200c52e433",
	"vm_pause":    "7e1ce23e31d94248b292c58ee3e5669e17e81a186efd6753a9b59f774efece22",
	"vm_reset":    "7e57b6a44c1034f22af0e354fa5202c2bad16fc0396471bde3464f4d29b86be4",
	"vm_restart":  "1c282c30225b6bcd81d3c30205d214c50c30655ebab0efc8d82c33408e5ea164",
	"vm_resume":   "71527e1da8ba497c87ff507253b42b002ce94e8c1e506527f6a43d51579762b2",
	"vm_save":     "2b7ca696387cfb3906b484dd8a60088ebf9e9132f7a521672b586525de5fb594",
	"vm_shutdown": "643c881d2a3749df217eb2b6c847eb2989e6ce420684daf2bf196018bb0153d6",
	"vm_start":    "120bd252b06097346e8656a3afe16e92f634b4c3b214841621ffb000d23de13c",
	"vm_turn_off": "71c79f3fb86ff59cc5deb8ae88e144d37879d37a0f8bb6f1a75b5b5e4eea445c",
}
