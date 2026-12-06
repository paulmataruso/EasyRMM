package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "90c41941179f8eb1b5184de7351b95e2a1905fa77f8d3c57bbab72b5bc321e94",
	"job_cancel":       "e9f03ab678de65619219066724839fefc7ee1301ab471e79917840fe52ab92a5",
	"leftovers_delete": "e44f32be4222672e3e0dfb6b2a8144d3753af8762fad534d5c5196ec44575457",
	"leftovers_list":   "41342327b6812f151909825826759a3c9dbd266783ce53e0a922270f3621a553",
	"op_close":         "1ea9f74aa9ede461024460d6a78624ecf9575b281979ee9b60fe469eb8175f60",
	"op_resume":        "0d85d1e1bda19d9e8bafb77281ae7d2bfae7951eb779700bac8549f774f77519",
	"op_rollback":      "6349e1f807bfd278d0f5ae84ce58b17108685fdb4a0b5ae701b7c98eddee78f5",
	"op_status":        "56902fa94b621cd8ad7bf165b68655b8de3581f0086ef6f97f37ce84412faafb",
	"runner_repair":    "58598bae18231c659df351fdedff81eb3f9c61086bf87721ae9e7e9461abf05f",
}
