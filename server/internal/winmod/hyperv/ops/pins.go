package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "ea5cde2707c8fdb6c316d6f2a570a435c1eb8b0e7080841eb4eaa6f5248b1b50",
	"job_cancel":       "e27d6fac235fe9e8b80cea4947d484bafacf5610b8fa1bc348e33bfd952d3b9f",
	"leftovers_delete": "fceaa737ff8f8475d55caaacc6b060d7fbc8984d1b8d52ead3b0e64210550bcd",
	"leftovers_list":   "55ae41dfebee7b1d8a9bc9efaeafa2d94a5b2e00e5862c4419e5c4922930d45a",
	"op_close":         "2091091910f854972f4fabe944e89e0b8953d6b5e851d289bce5f41b7333936d",
	"op_resume":        "774bba28ebbb579aab28dc033b30de61129b4c36836847e1f8ea1db9a43b38ad",
	"op_rollback":      "1b263e37a1e48fdae76d300b5bd22c6294e279b301aad94e4cca59a5a1b00dff",
	"op_status":        "a02554500626ad87be58c4fa2e7ff997a2e6f546b7b74658327e7bdd627ec1f8",
	"runner_repair":    "2d67df38fe0c71b6db0636681aad38c8a08c60dee9c98312768fd3d198810c60",
}
