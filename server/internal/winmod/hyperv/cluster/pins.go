package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "c8e1990ec58f7c4fcda6d2939d057127b1bb2c13949023917b48e96686272d4e",
	"cluster_status":          "9acb93eb18a8972c6d4f88eeb1a7e0353d4d05fc0988e77361401b311d603244",
	"cluster_vm_move":         "8c706d41f495c22e2383106ad3539430bd05965faa61f5d0191f8084c072baa2",
	"cluster_vm_move_storage": "a4bb03d514eca8db84b908ae1596ae6d147810d36a6d75fab92ae5ce5dbc5861",
	"cluster_vm_receive":      "54a29dd572d91d8e791f3c88671ce0eb71e0eefbbe4181375f8fbc5d9480a188",
}
