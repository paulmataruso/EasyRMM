package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export": "6ea0c1aab6b2166237906d964226f2f5cdb1877270a9a3d15bc2c6f2fe33d2b7",
	"import_check":      "7935560c8dbb82a760a35833badae6492807786fbb819f2979d0604cf3fb9451",
	"vm_export":         "4694c33e5a0a32ab721e91d20083dd716c5840b333186355021cc721b903f550",
	"vm_import":         "248a23341f997231df0e75f6da184e5e8fef3126631290b20674980b324ffe8c",
	"vm_move_storage":   "a93621ea9d153f3eda69a79a2dee9d8a2540f828c1fa3cc14cfc2ced319dfd7b",
}
