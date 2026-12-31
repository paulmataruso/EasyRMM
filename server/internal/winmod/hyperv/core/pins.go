package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "631e76bdafe392bcf365e310e5d988e5d08df9ee5ae090b5ff7236ee0e9fffb0",
	"host_enhanced_session": "d2df1391b59b1803e2d09d2018a293b0c59a01cd181cd06e7da865fc72ae713b",
	"inventory":             "72b4ebab5fdeb67c08fbdbc1aae687539c10584e43593f0f8753c0d997cda366",
	"status":                "21126efb96dce366b1aa668ca72f6bbf5d26e49b7a8007d3e3f888914d655716",
	"tasks":                 "4dd22a16625e6021c8bf87548a9b29e54fb6e15dec4436228ca4737bc8ea346b",
	"tools_install":         "9bd0daff9359c3026c9b78530baa5e671d1add5ee66f3ecf9aac89e9da984049",
	"vm_get":                "5718736b8fc74aadadd1d577f5bae873c7501f14e42bcccb57a4993f0cab5334",
	"vm_list":               "dfbbaa5419d1b92a33795918925dbc363b19996365c0b115d3d16a0615676703",
}
