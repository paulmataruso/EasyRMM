package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "93cd023400d3a784a08579f354ff4cca00b8149ca41c5be5ae6cbde700660c8c",
	"vhd_convert":    "021fcfd7d35c2d26be8022e79888f9e9852c82bd1a8a6dd77d98d430f7923ef2",
	"vhd_copy":       "3d1b2c82c46f8ee70b9bb1e9247da1a692725336ef20976eaa00795ab37a4b0d",
	"vhd_create":     "f731f833faf5ff6e3c676f20921196fcd838c55c7d44a788b8831f980efc190f",
	"vhd_delete":     "e5d4311c2a6409e6175b23ac3dfe8f1bf7018f371137167c365b384d02861d37",
	"vhd_expand":     "f87c5bd49aeb25cc3ec31dbf5a715c718e85c77d614cbac04434a1ea19a4ce13",
	"vhd_get":        "2d7979132fb6b2032256e0d41905e582e09867008fbc7513a65b1ce7a94c4d1b",
	"vhd_list":       "ecd1acd297fc9c1f1fa2b3be812f61e556e0659c0c64ce564310dbc9296959ef",
	"vhd_merge":      "edd1b8175ec23835fc3c3d94295300dfee00f40d44bc05e8298eeeb69a375f9d",
	"vhd_shrink":     "606b443d93eb7ff9fed3f5c5aead70466ebbf069c0d4a7d11ce8c2db3c6727cf",
	"vm_disk_attach": "275284d88382227a13e2f445a82ebd27160793c626b8f1abb8dbf6b2dcdf850c",
	"vm_disk_detach": "040c44262e28de050306f3d2e350f399b297a8b4875f5aa3640ed754e3171fcc",
	"vm_dvd_set":     "3bd5f29ede678b210d35d13304fd2ed066faba19b3e1b6d5e107f667f31ff668",
}
