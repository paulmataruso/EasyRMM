package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "bb8617494304db4defb6b74f07b4c5bc5b0d2e267140c6ca5e9382bc953cf433",
	"vm_pause":    "64648c2e2d5cff1eba96c1b863e0fdd17b0b54d75ed65d4f2bd31041f96e59dd",
	"vm_reset":    "8ef46363aeda72fff639d306ad41706f191ed622cf2833b6ee10ac3b8b32e6ce",
	"vm_restart":  "13734098a578b981861946dad392d483666ef14cc53b7d3d262207fe807db5cf",
	"vm_resume":   "70d8c1f8915b4c81fb952c1c1f080c6c6aebeb5e58e9c0884fbc1629d79f19cb",
	"vm_save":     "d8918f2985fc665cee6c7cf9155e22abe3f5242837a3e4e0c8c1a066cc29f079",
	"vm_shutdown": "37b14ccda09c43008ea424c47aac7cb131465c74ddda1a98860e6fa834821181",
	"vm_start":    "3cbb9616fd31618256ebdb1392960c9ac836bbdcc29e3a1f31c69a72757b061d",
	"vm_turn_off": "7348d6b85ee83d45f2f1946c24b91af5d60fc886fc4dad06f4c5b3612260c511",
}
