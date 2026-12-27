package migrate

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_migrate":         "a17455d0a62020fae1dc3c841264396e0163aee0b1d91ccd9c57ec7a43366270",
	"vm_migrate_check":   "fbe7db0d8ea311aa15ce0278e9b367b578e957c18de7dcfeadf61da9ed866b47",
	"vm_migrate_receive": "9039bcdd203b8bee02a95214656b6fac2d70fa00af52b2d782b6deb6ea2c2af4",
}
