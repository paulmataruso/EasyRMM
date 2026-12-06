package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "c16387e10b9626f408b49344390a2cc87d51429f2e0f049536699a78ae588a38",
	"vm_pause":    "33a5307a403254b480b169466525ba0c4c89a31a647223fa6a7051e66f35c73b",
	"vm_reset":    "91ee30c7a0c23e61c29619e86e7d3492ca6c68993ebda19628e0f134774fd668",
	"vm_restart":  "e80f43abe0f38ec697b73cf4ec6d8d126deae9e7e166ddafd8c9f08460d7f6cf",
	"vm_resume":   "09d606ff1b3b1542e452721920b2a271bbafb77a8ad6c13dea6da0dac51db69e",
	"vm_save":     "c7884ad6187b9162c0d1b4340d8b646b89be741ff3c3d38d0b1d9e78f0490b79",
	"vm_shutdown": "2441286bebe67f4fcbf0d46e7acca43aa684200eddcfaa279034a3c31abb68ce",
	"vm_start":    "4fde9a4c0106bffcead523c03e3f103b698b19ab5866dfaca00fd1d43f393cd1",
	"vm_turn_off": "0a200022d870b02a6d39278e6c1598af2e4f00c3ce46fce8d4faadfd878c0ab8",
}
