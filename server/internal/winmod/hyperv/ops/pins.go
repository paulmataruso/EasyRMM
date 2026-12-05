package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "e6d0df9757b75fd4b6bef4163257088ca40c9abc7ecd6d2ff239f661a0ad62dd",
	"job_cancel":       "6f8ddfc454d8395825147d5bb99df907ff121e2a3da5ec763738a4181d97d8e5",
	"leftovers_delete": "e131c48542af3517a7b056c4d2c32dd75c7f216b4854b24dc1bd5d16c06377e3",
	"leftovers_list":   "931e183c557df2cd49ed45cefd02faf46f8a6228f2fbaeb65be48e09581eaef2",
	"op_close":         "8756866fe1e174c82acc63910d2bc394f544c314bdbf9f2891e2245a32103db9",
	"op_resume":        "092a98224354db536313d8b2e20a883fd16dd51a7d1c5eb56e1245e21e323d30",
	"op_rollback":      "4294579aa783d340efd3bbfa9ba7e05a4ec90afa4c783a6145c4bf1e8cf2a933",
	"op_status":        "e30d8cb9a1dd31d3bc9ae61c3d188c2ee5e120be92ad8ce16ac5726dfd6915e2",
	"runner_repair":    "efd204b760f16125d1699be11e22fad19fae541b55f4f448e3bb51229346e424",
}
