package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "f7ea3af4d82c8d1173107d9c25f66bb11859bbd0e41c93a2f875e8fc77d5bb4f",
	"replica_enable":           "0a5a56f013cf60985c156ad35f7698e2f37719f8f37c1d94e8cefd7cd265801c",
	"replica_failover_planned": "678321d08e51bce5a5eafbbe9acc6b840d0e8fe9d4d370181e562f648c082cdd",
	"replica_failover_test":    "4e236c347ccdc3c9392ced941d5d2fdbb3231265ab3cb28e4cb4b19f6da71891",
	"replica_remove":           "ef3ffb1504fa5d12fc7afc6986fdf3a900a7584916bdb230b04304af6b60c280",
	"replica_reverse":          "aa8c6a608281aedcc25ae09aa0b442dbad153d8dc53655e84ecf48fab66619a6",
	"replica_status":           "11d6057161e324648b82d45ab652224029391a43726933ff8a2e338736bcb5bc",
}
