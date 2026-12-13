package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create": "6a4adfc292060b29e69388b098da5c92cd87527bac293fcc87ffec189c198023",
	"switch_list":   "83ba91bcb2e9bec28459d888763de91ad1f772e926f8fc403ec88801e046087c",
	"switch_remove": "b5f065713a1c5e115628c651068bd55710a1d02a7415c17d980b430d66003682",
	"switch_set":    "fa71b29e44e53f1c72b66e0c0c28c10c54b629912f4a7ca08bc09c869e0d14ff",
	"vm_nic_add":    "745eb9cfcb91e7481ef21d631720f76b1f5be0c4195693e633bd6fcdf97e9781",
	"vm_nic_remove": "403281a1f70dc758aac9e001210fc1804271244e1932151fae08e33949ec12be",
	"vm_nic_set":    "c2ec8561ec055019b04b3eeaa203523a5c1761427168de57dbbe752bc0c970bf",
}
