package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "bcfa2510f5d4708dd7359374f42d2b43e4b9e2693e8344518096a71cc9871150",
	"job_cancel":       "767a770f4563e1bc9574408ab8487cf156585f70388c3cb5c58de5360c8a4f5c",
	"leftovers_delete": "f2b570b0f50bc2f3ef80dcbd805fc751f3d78b38a18f653d52150ef772dc3165",
	"leftovers_list":   "afb007e0e97cf77b4fc1cbcd24fef6595dde6092fdbc3504241175e30bc25b14",
	"op_close":         "4967eb58d3ce3e5458b8c41b67122d4032f1cbd273d6d328e2fedcf04c913658",
	"op_resume":        "23697d00cc3d05a6483706bf18c308041cb8c65a9bb11008e360d07610b45c58",
	"op_rollback":      "21f22f24b37de7c50343c224acbac8ff6d7120d6b6e950e927cf0536a9fad51d",
	"op_status":        "fc564dcec47f0e4075d14a562912b6b4ee270a23b886bc8610f30d43731a4819",
	"runner_repair":    "5598833341dcf822bc7f444bae70e6891c559056096b525a691f70bfe0753308",
}
