package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "174fcbce4ba531c49365738461962c7497d13fe6c657e367e3aa4e9f8cea64e6",
	"vm_pause":    "8665e3b66ec68982cd8b6875e30e63305ff5b959174b3c02b532974f840771fb",
	"vm_reset":    "d2392e6cc3dd19d58237909e0832d1882dff74678edbc48db468c7c01df6a2fe",
	"vm_restart":  "9f244f0999c8f6168e175773240b56cf0a0224e097b1caae0f001f264c84dd37",
	"vm_resume":   "e86de8d288227bb8d05c6193557d6a28fe7f0de4dca8fe04af6015f472f0b20c",
	"vm_save":     "5254f8f11a4c3c3d160f124638421b7f747590fa98540206d013e92cd337e6f0",
	"vm_shutdown": "b0c9df1809820277e1ae72594942e0cc0ae8427974759b6c8d79dfce0f0244d2",
	"vm_start":    "5239fbe35073f175d53540469d0796c0ef12b2aa877374d35869af57e8e3c6f8",
	"vm_turn_off": "14f5f419174a14ea5c6e31ac25e3d161625c8e7105c54804ff8ebccb17b3ba3a",
}
