package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "efc9dd15b2e2a925cbe429566d35aac72b38471dce1dea21d561d22602070071",
	"switch_external_create": "3352b2555d715b57c2afe1ec3638baa1c4e538cff742595ebdb1162e593579b9",
	"switch_external_remove": "faca06b75e90bc1f667d4c1834acc1531e48948f33abfcd9ec14896ccd3a8e36",
	"switch_external_set":    "681a724a9ac24cc47f2cc64cf773d0681c2a3b058d88808fa61229b367d3c577",
	"switch_list":            "8b87df415ef646be4e714a22c758165c0948e0236e4b7e1da61058fed3866048",
	"switch_remove":          "c0e4dbef9624cb48125c49ab27129ccea8c42cfc37a6ee7340a66aef84d4807b",
	"switch_set":             "f78181230e8a7afdb30b7b3bf6f49fd40725d0a7ec6c976d5153dd62388e2ec9",
	"vm_nic_add":             "5542382170bccb69ee1f0162f009a505b66ec8108b666ae2ce1ed80662c5bfd8",
	"vm_nic_remove":          "3ce6f52c8bb0a4f7df141bfed2cde79deb5f41615a1b9348b923b6762961489a",
	"vm_nic_set":             "daf95d8dd31a388e41abd5bb81fdfbcf65558071b017afc781719b857ad867d4",
}
