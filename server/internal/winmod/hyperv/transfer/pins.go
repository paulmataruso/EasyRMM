package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export": "f5032b4cdfc8487f5b3478c1670006afe8f7f0ce8878ff9b2a4c68afdfe8140c",
	"import_check":      "01ed27abbe70655e52afba5ce2e9ef49dfe6ddd92cf0c061570e94ec2ff6417e",
	"vm_export":         "897d673362b1e9dbd8b26e5cd9131e946af6cbfb74fefef102c95b46e747b00c",
	"vm_import":         "2a37272a9fc3ad6459039fdab8e46fc24e8c23a6402371edaebd68fa86ad51a6",
	"vm_move_storage":   "1ddf5626f01d41f7270ebd256c8d8687f5195d27c97e6041f722706c6de49cd7",
}
