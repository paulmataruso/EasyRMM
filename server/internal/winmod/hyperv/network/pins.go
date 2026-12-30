package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "dafcc8b9a5e5bc8586ace293b7c92b0c36bff0391eb89c2bd3f663994eec11db",
	"switch_external_create": "21f80dc0e5cf4cdce9b77ad06d1c9e8247f3aa111f3dfeab43daf7414f296db6",
	"switch_external_remove": "73e23ebfb49719911b6b9256b39724c369b12fdd9a8f8a53f0779d29eeb83381",
	"switch_external_set":    "1c35285108fece4a850a96bb00a171397344261c58beac18e553e4ade5a157c1",
	"switch_list":            "17225194e7df1a99c4f52db76bac01a7d1cc9eb2e8935c6b88c82e6fe0f8a8e4",
	"switch_remove":          "23ba3dbcb5d2d8239cf210282a3f69ee5800f79dfabe0c8a5d105971acfd05a6",
	"switch_set":             "f98203d123c03f4cebe3055c45c40dca1d351b1813f8df5ac3aa858407d04cd9",
	"vm_nic_add":             "18d46d8a4e70cd6a96f32d24cb723c9f6d9383e2d7e25f63662047e706d6d391",
	"vm_nic_remove":          "7441c600aa343b8c8e0801f6c23ad11ce0b02109ca2f2c59e1f435570fc6fea0",
	"vm_nic_set":             "958c70aa6d0daf6e3759f0d42b2643b332e4848cb8813437b6340eae71a28929",
}
