package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "54713e297c998d5efec88b636eafe991f7bad9bb5adc0c31636beba083f9c7ce",
	"cluster_role_stop":       "03db79527d02bbed358484898dfc171f2a978d51c5e2976be36c5d23365b2626",
	"cluster_role_turn_off":   "4981b12032bb5572f105ec091e3dd39fe24a3e75502ac2320d4b2692ad648fee",
	"cluster_status":          "bb286754f9572934f65ee54b6ebdebfc837484f0a5a75588fd92234dfcac8564",
	"cluster_vm_move":         "a7be70102fca1a39f3c106217c3ce9551cf4103a020a331591bd374b6b2cdc1f",
	"cluster_vm_move_storage": "e694744badf2c7ff4b9067a11c681944b11224aa34e0fa012821425358dd75ec",
	"cluster_vm_receive":      "35bf590bb6cca461adce63f6c6862a6e8130c0726a9f8ac175bf170ab7073b6a",
}
