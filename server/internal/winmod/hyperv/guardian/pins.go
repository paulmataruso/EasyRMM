package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "d7ba23b490b0599aed1e89377bc90b38076559fc83df31d58f608061e9904595",
	"guardian_import":        "e36eff0cef44cc6756f45ffd1de8aa29e3e25bff7a966cbe314e2ea71fb46c07",
	"guardian_receive":       "7c3472b60216250088f09cfb895615d3f0fc52a27a049669a496152d7d605215",
	"guardian_remove":        "364dc8ec3cfe67ed5af58eb93313ac892eece5256daba767ca8e819cf77b47df",
	"guardian_send":          "977d60909477e0d8e3dc51efe992c5efbabfd3a5bc55070bfec387db856e36f5",
	"host_guardians":         "8bcfc7100fa021aabea0f863fcbe43689dd207fdb5924cae76ad6f2399206c37",
	"vm_tpm_grant_host":      "c060b6619ae4d2e809e5f11d926d31437806e3bb904436b4bf60cdbc6a320937",
	"vm_tpm_status":          "ac0afa3f128c14740f870f16d6c238e9ffc4d76703e6184ce9ee334376003fe1",
}
