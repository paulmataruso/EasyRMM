package migrate

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_migrate":         "a17d4e9179cbf97109cb32a585bbdf50e52d095fab651d8190fbdc42ecbb1c74",
	"vm_migrate_check":   "d1a7143a19285cc980ed9d1e13c557c534f758d1a3e2b5090f174023e96f11b9",
	"vm_migrate_receive": "2a601b4589aa264d55de302eae51a95f62ea2980d1c862eed061aaf3b56c7b3a",
}
