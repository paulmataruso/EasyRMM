package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "7f076a26fa0f27410a29b7afb503e94deca0b3c195aa23b678978ed4db133319",
	"vm_pause":    "30a213b33ac5c8d15ec169d2443bc3b6ae319df0d6b29f274e773aaaa6d22821",
	"vm_reset":    "ecb20913d437a6d031c71be6339c2d1b4e928d043956cb16be218049e4a5c299",
	"vm_restart":  "32797213e9701811249743b7ca668776d7680255f0019f0b1187e84590892ac3",
	"vm_resume":   "cd1620b26bb836bfe8e897876ee125a7bc15e1f2fefe6f3ee0128c2fdb6914a7",
	"vm_save":     "7101be5d18d8113e6f845d66d54bf4c4845c59721ec9cc5fa28054ddc67a8894",
	"vm_shutdown": "7186e4f4fcd41c229b497166865a16bfe05e20acc3feea490b2ffa030a2460ea",
	"vm_start":    "a88cdb261a2c4d60c796aa9facb5850112a5da262e7861462953fa5b5235c4cc",
	"vm_turn_off": "0e434fa2ed9bb6ea7029390dd57fa6d9fb90be4556eb27c8802bdc0a7197658e",
}
