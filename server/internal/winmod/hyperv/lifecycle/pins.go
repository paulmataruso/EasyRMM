package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":          "bc63cfd0966bcbcff5c87fc9ed3ffd592f1c01b29e0d77a33ea8dc59682aadcb",
	"vm_pause":           "6a14ce945188b25cf98cf596ccb84fd23bced751af6f76a62f0ba35a04549805",
	"vm_remove_old_copy": "cfc735e2040efedc157b5e2c41812d06b961ce5119443f9bf5cd203725aed183",
	"vm_reset":           "a4801fefa3703e79ab8959df748c422001649bbde65a3fd159ffe17f08651657",
	"vm_restart":         "3748f2609e46905af233b28a5bb8eee77c5980dc73a8da5a2d847b6555640e7e",
	"vm_resume":          "fafdcde17a8b1f227261e225f3b4191d5ca9ae6bf40d3e29f8b894c875b7108b",
	"vm_save":            "80347b9bff31b70ee0bd52631405bdea5709f37436ab2d532c8631263231dbee",
	"vm_shutdown":        "264e5ecf95e91b2239501dbd592cf05bb28bdb6ccb1ad01b37374022875b7e5f",
	"vm_start":           "a417bedb8041a0dca2a9fc43383237d4d72a8c77f3a2a63efd9f3a03b6ae8d0a",
	"vm_turn_off":        "68a3295db8ddf0e6a57b951982f830ce71482a6286f53ba2bc448d55dc21dda3",
}
