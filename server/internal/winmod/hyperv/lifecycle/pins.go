package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":          "067e9e8f76410bc6ec274b6bca96bc1442d473a8ee6fb9f9e9565c529562be0f",
	"vm_pause":           "93590990de8411ab72ca03ac2fb41d549a1923cc7d658704712c6ae1fc063f68",
	"vm_remove_old_copy": "a2d4605b438fbd09398b892198d214ba68c843ab647a02070f35e3ba713733a2",
	"vm_reset":           "2a57eacd31f5ed582e939c6db36df83b851ede5dbc34ee84c0e858afb47ee256",
	"vm_restart":         "9d19fee75b10e346f4da83cc8f8d00b00a7a566a3aba1765512d9204d9054f7c",
	"vm_resume":          "6e6f1104f9c167d79ef141582e9f8381ffcc22641d7ec2fb31a632fe865cf359",
	"vm_save":            "3ce71029e84d8e77aadbce41218ef85db1014f3c5d6ed9563fee983fb737cc99",
	"vm_shutdown":        "30e4dc2f552280172c19abd5ab565e09ddd8fe958871540959b462324353c3a2",
	"vm_start":           "56bbc83b9441c2a62d6e0d96e9412c090e344bd4546f67619c2f427a0389096b",
	"vm_turn_off":        "6a99c68545286b803fb4c7d091176f1b82d0e3feb0b9de033709d1ac86b324cb",
}
