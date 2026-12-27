package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "99f124b408208aad6cc2232338d256d93a3b4889ff31036a471c35d6ad72e391",
	"guardian_import":        "6a8d69df93d7214f79af9ec7c1bf01aecf35e90b8c8614c74403d2bb9c896dc5",
	"guardian_receive":       "4a45c3e5949e71a2b58a8c1e6950da9a6c6a53bc306e69b1af2be042ad457b63",
	"guardian_remove":        "82309cdc550413e8e87e8d8ce40d6cbc976d660d5ad5f922e291eefb990fe45e",
	"guardian_send":          "b3020fbab6fa63309f41b3d48a39f5d954de523e582a46f8617aa4b434194bc0",
	"host_guardians":         "d608d397d7c2ad3c3ccd244cf320f7eb32f67efad14c9eed590b5370d221812f",
	"vm_tpm_grant_host":      "4015d0a76d1bc6ad51c46fdd5d0850dc9670dbd5574dca34e3b3d4033e76acb4",
	"vm_tpm_status":          "0c03187140a71d7efce02bdce23ce48ad8b78a3024336d183557c0d4cdfb5d5d",
}
