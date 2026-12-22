package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "60d359b700bcd6eac8192994b430503a50ee4f0425af0674918a6881d41f1975",
	"vm_pause":    "ac4c963d3ad23a528d70fa535a270c9636e7b79609c42ad308dd1a99074bd6da",
	"vm_reset":    "dfe8dc8358e9348a0be5818339d283f1de7770beee6b1528b174a0c178cee81a",
	"vm_restart":  "b8350eca86ce1f42347f8a06bf72cda08b0b3087ff6f58bf1e1993c32147d7e2",
	"vm_resume":   "1d5565e799bdeee4cc5115ccdbfd8a1dc39386775c352cf1977d424a9731bf16",
	"vm_save":     "68bb5465d1a896e1d511e1b587ebb5395f592f59dd1f1bd0bd67003d449b31c9",
	"vm_shutdown": "64b6548652364548106febb5eefed2222579425b8cf93b71b3b3db0b7bc8611a",
	"vm_start":    "7ce07c8d66701a94e0ada78d6a29bc71dce7c163f5750cc09242f003c7b2dcd1",
	"vm_turn_off": "935a8eae47c4173d22a3f2b6d755fee7ebc3bb7539bb738034a3be84abcdf539",
}
