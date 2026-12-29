package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "9d8f9fc5cd5e6ff68f622f7de56f9f66238765704d97706a9f2d5a88ce79660f",
	"switch_external_create": "276326984c6aab9f4abf57562c0e6ca57fc0f71a22446abcf5581bb142acbea6",
	"switch_external_remove": "e8d1239f268fb45510b798709b8d7d91ccf05b47294e8c31c4d8e0f25979a34f",
	"switch_external_set":    "efc2fa7bbad054ce820a6503727f04d0882b971f3e4a0f43e68310f126c1f651",
	"switch_list":            "b016f0a54221d5e8cca9e5f0b2e2547bfff6ea2f39468a4b8832854be5ba81a1",
	"switch_remove":          "292ffdf59abbbd51d236543d2400f7535543ad759c1cefd1554527cb61f1227e",
	"switch_set":             "67871519c8915973b0804c373bafe38e3a0885a896eef355e750e6c09c367d3b",
	"vm_nic_add":             "d5b1cee0068aa4ba02655312aed0b593a2e7cd71673654a8de7fa020d03f3d49",
	"vm_nic_remove":          "03352dda6137ac76f290d1fb992caf8184ffe568a4181fb4e7c6252f60697821",
	"vm_nic_set":             "45e54eb558ea7881f5a568c37186421568fe28217b39a07e036e95198d766b58",
}
