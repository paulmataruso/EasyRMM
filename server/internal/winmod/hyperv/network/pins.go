package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "f41fd4e39c3d6395ff76d2b0b90a53545ea057fe8ed39480e8eb856ea3265f8a",
	"switch_external_create": "cf3d50593d2b106657e55661d38349804c08af6428164550ea80ad52d6b221fe",
	"switch_external_remove": "5c7332b34f12fb78bec88e1af87bfa5f2c6d8985185d8089fbfb7e08290f4832",
	"switch_external_set":    "0e7644186d666e5ce7b221bf63fca3bda0c946f3a7014abce9bc12f1fbde9b87",
	"switch_list":            "59ff3e5595bb0510970a84772465e69702770aabfc98892d851593c02a742a3e",
	"switch_remove":          "db2ea247139b2b7089538d58d2bae7679d60492204e5cc64e334b39fa810883f",
	"switch_set":             "b21a6cb05ce88313e8f5a871c928baabfc7b8e67986f307e96d1b650499d119f",
	"vm_nic_add":             "65e2bcd6a4ce66ff5ddb84f63a662250fc029e88200326cba03899c1e8f7f918",
	"vm_nic_remove":          "b99740d34f240938b77874a498d9039e8e9e79481667b5820ff06143b3c2f4f2",
	"vm_nic_set":             "caae4042f1a907ced812430151175fb9da8fee556b162d54e99e8c9effa7cd36",
}
