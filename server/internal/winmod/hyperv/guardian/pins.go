package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "6d7f94471cd66013754c1bef33520d611b2f22aa74bbfedef9d71b4b643f8240",
	"guardian_import":        "020aaafcbb89b048efbcfc7a6c236f358eccedb2a204eb6e15d4dfd8ef81c4df",
	"guardian_receive":       "6f326ffbea828c2b74d2acc16f7979a8100671f7c9f53dc44258491fb2b24654",
	"guardian_remove":        "9f8d38b93ce4ba0d377ac8ada09d0f3350627810296cbf7a00d3822c1adc7b3f",
	"guardian_send":          "7cbed11510db1b74b377bf77a9b5f5bb8ec0a715c8500986370d6b1ea06e9a2c",
	"host_guardians":         "d85e21a17e5d44d1d5a285570ee428944fcf920af24434b50e97dd5b75949ba2",
	"vm_tpm_grant_host":      "ac7219d0a2aae87ef16598bd864afe45d7e0efecfa5e5477898aea5844794b3e",
	"vm_tpm_status":          "d6b51bce1bf79f72629f6cb262f86674aad0beb3d97d61cf90d4ef6bd566153e",
}
