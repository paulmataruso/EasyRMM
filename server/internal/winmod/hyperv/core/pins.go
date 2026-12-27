package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "47956775a772f45bca99c57cd7004004a231f0951491813d4741dc3b1d9ae949",
	"host_enhanced_session": "0a40492c5a56d2a05fe94ff8304c77a5833899353e4974c94c4df64b4c25e822",
	"inventory":             "7731167f3606c2f40ae7932007b34728d9e95c3587abb794fa7c72d103ec8f3b",
	"status":                "4d9b9b44e31b52d583c649af0618a6d1941a6064c248dd5ff0fb8395b9153ac1",
	"tasks":                 "934ca9b9e6e4b4f1362623a7dcb56977415e5dfd80271e4848deef74fb963cf8",
	"tools_install":         "75825f143cabb8d09d39a0f0d4c1f2d5e809f4b0a96783b83d592f8a87454050",
	"vm_get":                "0341f3466463e3d9a27980f7b7fcb633cb2acaf645106e987948229f198367d3",
	"vm_list":               "06409f2fe70eac55eb5cf2c0da7983d45925ed02dda2512b61dbcde8a813a635",
}
