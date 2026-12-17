package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "f7ea3af4d82c8d1173107d9c25f66bb11859bbd0e41c93a2f875e8fc77d5bb4f",
	"replica_enable":           "0a5a56f013cf60985c156ad35f7698e2f37719f8f37c1d94e8cefd7cd265801c",
	"replica_failover_planned": "1ff40772426cb7195a85a157a6674dc42ccfdf7ab8179abdca2e077d45307b41",
	"replica_failover_test":    "5c2252bef23613c48fb071789095c2183daa753f179f138ef39233fc1c65a75c",
	"replica_remove":           "ef3ffb1504fa5d12fc7afc6986fdf3a900a7584916bdb230b04304af6b60c280",
	"replica_reverse":          "aa8c6a608281aedcc25ae09aa0b442dbad153d8dc53655e84ecf48fab66619a6",
	"replica_status":           "11d6057161e324648b82d45ab652224029391a43726933ff8a2e338736bcb5bc",
}
