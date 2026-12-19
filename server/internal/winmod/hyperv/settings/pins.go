package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "6e47f95db1c7b81128f7e56be41bbb857eb9588baee34072553d7aefddd61cb6",
	"vm_metering_set":    "797fc326344336c90d34e5acde6180066af2ccde1efafa86cb944545fc869b74",
	"vm_set_firmware":    "c158c845effd0157e4b27c2bb2d6faef299b70658ed52755f1db52312591cd14",
	"vm_set_general":     "668b4291e473879ef00c27491431fc46ff400b3855a622e241973bd5b7cd5639",
	"vm_set_memory":      "fd8e39b0fa8b24fc1b6e9283ddaa3d83e1d7e95813821b0cae7f3d77bbdbafbd",
	"vm_set_processor":   "455fa5d945eb92a66a184a47d54e48035ca6e90e807388c7b84b8a60f12473dc",
	"vm_tpm_disable":     "c46ccda3043041ba7d278eda52b2f451af6c6e4017e842c11658f0c240ff91f6",
	"vm_tpm_enable":      "884e099e8999e65928a029dbaf5564485f189b35a0b5923a556fde555f7e428f",
	"vm_upgrade_version": "93febff094a971184ed9e85722184976722e0ce043f2edb4e67f7a79623f3c2a",
}
