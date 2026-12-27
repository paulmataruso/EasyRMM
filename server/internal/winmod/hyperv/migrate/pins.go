package migrate

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_migrate":         "54ca7fd4ed4e41dc794a330be1bcdd8fb52b6e66f97c6969325e3b20c5bccfb0",
	"vm_migrate_check":   "4a62fa7f6d42f2e1b537e6c0235fa5f53bd8deff56c995c07ce2de8852ce0760",
	"vm_migrate_receive": "6d5abd5da8c3d194b829a1d80d142c17ab19fda079cf2ae8297098f20f6a452f",
}
