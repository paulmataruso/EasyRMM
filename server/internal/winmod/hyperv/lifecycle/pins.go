package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "8e6f7fe7a707d7010d53de27be214fb525cf634af5e0aba2f22f13f10749b825",
	"vm_pause":    "5d5158d34e1d6b20cc5ad069d5e6355a8ed20dfe48c998a54b344828671dbec8",
	"vm_reset":    "4f4382ab46b779925d398f42cf2e53f33a4bf0d339df49e8c7f6a0209adaf1fe",
	"vm_restart":  "c62cbd4beae87f99a6e02eaa34c549d3c0f990f87a2dfd6c2d602b1b45e99bd4",
	"vm_resume":   "57ec7750cdd2398a27acbe8e583de686175d1f1772d3cbd3db1dd161068d682f",
	"vm_save":     "99e1e494ac7d6fa38d91304cb32f63cc945fd040aa6b23b4d677552191549a4e",
	"vm_shutdown": "8b945e6507b95e5de705d56761530fd087c9949cdec00aeba14f485924309684",
	"vm_start":    "abf1b6329fbe801b88cd7dba1737b8427e6240898a0ea487c9444e7a0ce3c117",
	"vm_turn_off": "57d6aa2987ef6e7c6816087724afa7ae4591d4659de603a61b7174d9b1e235fa",
}
