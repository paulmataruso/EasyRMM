package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":          "a8ba17c6f67f88507855db6f6f69771e2e326c766563e7629d70832036d9b17e",
	"vm_pause":           "0a0d4c31e5e1bea739d81ff7ada01e118d1d4421c83960736c25eca83ae12608",
	"vm_remove_old_copy": "ab636ce22dec67717ca32ae516b6771565b88f32945a96e41c355f97927545c1",
	"vm_reset":           "d6598c43193945d2bd47abe92954b66c8de3cd024617aab00834598e8718f432",
	"vm_restart":         "fa886eaf89b719f9b6986e9725a5f0955260731522cc2e2696dc59dfa0c05921",
	"vm_resume":          "5f900e6e2ec58ddc55fb8f35a89f9a8a6212941cd8e33ddcf67c8ea6f9557352",
	"vm_save":            "e69fced317c062517bd52d6771168cdd0761b9ccb5c6652c48e4f749cf41ce83",
	"vm_shutdown":        "c902fd415a63f31db6dc91031cdc2c38fdf3e3ab605f6ac2c08ac7e2e91700cf",
	"vm_start":           "cd613d5663493ceb6b6e061835d8df41fedc3f6cec642e0d9c57c03f2c9cb5b2",
	"vm_turn_off":        "6f2a3f07c1c13ffa6d598b8402efa6b6e1b8e369ea3aa3ca779f83385d02f193",
}
