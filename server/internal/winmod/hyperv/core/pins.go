package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "2303cbdc78299cdf86ae4955122b963aa2fe837838b674996709d8ad47081828",
	"host_enhanced_session": "2448b0c3dcc5ea452302d3c5e2dae69ed975c896e5c60edbbc334f60767dca54",
	"inventory":             "84f78417a671951054ae835f4f83fd7d11cddd3aad7c6ccf92e67bee905c249d",
	"status":                "f3bf8e9709185d5856ad29af4f8469a6174af6392bcb83f863abc74c480592f5",
	"tasks":                 "6f0fd4dbf19f0ed204b6066261b0965d5c535d6bcde4bea78edf2e74df0d48d5",
	"tools_install":         "09edc18d1032cec074516d9c92941647916e22b02a008f3d57da91d4322ae72b",
	"vm_get":                "9523d00cd22add067bd853ace10101129e76f202121aee0cdbaa79a10026160b",
	"vm_list":               "314d96720280e7ab6b5bdc28fb203acdf7189c06a201b67de6177fca71fe1bd6",
}
