package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "a60c79e041b6b1dc6a9bc7f4f9e89369af24d8447233ee0bebef0d3e768dd281",
	"host_enhanced_session": "59e447cc4c7a5515bda36473622d9c899819746452931c2a4ecfa63a5def0862",
	"inventory":             "7471d030b23ccb0d3af773b628bacd9cbf06fda45b41cb174297257035432d94",
	"status":                "dfc151a1d35e25509293b20011743cf24b8ac89b7c1d15d915d68f12f714abf9",
	"tasks":                 "2fad0ed15eebabd9e7094a5ed83c836436a4f157e0e533d4af2c86ea636b7ac7",
	"tools_install":         "b49a35110032d8a07673fc0cb2bc522f6235df9e622af8efa45e2968bb7e0d78",
	"vm_get":                "5de5f22e138e03d24e161742cb241e2faad8138fddbe7259e85f2fba33987837",
	"vm_list":               "0e39f9880df6bf1d4b9582dfae98d479255e93407951a63ce9f5a0279a4a8a47",
}
