package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "d4185fd029bea7f6992d52e4870a8e7a8a56b4c4bca2f5b0bfb030cfe3d506c4",
	"vm_pause":    "64a3df21704a0f8d55a302aaf73a9e40cc8ba5b0a3c6d971e31de3031efd577d",
	"vm_reset":    "bf477928d982e3cb1631c7f374db9563b6fcb1c9ae212e1c156889f73019cb31",
	"vm_restart":  "2f293e947b74dff3095df03ac6e8bb9e8fdb70658cbbf5f5cd0720c226ebac35",
	"vm_resume":   "7468aeeb902201bfb96837d8b358f23f59a94a25d3b23ae5b1630e3837ea9cd8",
	"vm_save":     "85e66a7f18827df618d620be90bd3e803dde15253fe82c34493b505e264cb461",
	"vm_shutdown": "3857941d324d847ab1af3013d5f73c527a40db0ba405aab2f2e3dd52f4c37787",
	"vm_start":    "b51ccc2e1ad2195b754bccfe58bc5a1740c81415ad080b8dd78d54bb54c255de",
	"vm_turn_off": "09efc8700bf20c4295786bd1fefb278a0dca12e326f95c9f5f2492f3340768dd",
}
