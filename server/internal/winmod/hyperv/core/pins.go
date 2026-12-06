package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "c0d7c2577ead9d24a160dd77354cc0a7ceaddccb87a50f032f9a62d15c625c81",
	"inventory":     "1d72b44f17bbe8405be60f61a0cab6b39f965feafab62b64345779ad649a9d80",
	"status":        "de63e88334973de9c597f82e87c4d2ae43c912cbb501905f382487581099f668",
	"tasks":         "ac6793f2d837a1c71bc0533bc289175470920a01ec5d0e5d44664661885fbb87",
	"tools_install": "11e41182b5b61d90e00048bfc5c9925159f3ea5b9b815c2eb101c11da1f0661a",
	"vm_get":        "8e8e8245738bdfcbd8bf0ba029029902eee21c8c600ae3eabced811752b9485c",
	"vm_list":       "4fa36b6c8f3a2f25f9cc2cb54eb553426aeb0d19c5d8184920dc94e520d7fca8",
}
