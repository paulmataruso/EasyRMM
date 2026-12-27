package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "649199e390f53d0f37dae7e4cf3ea09044df45388606b450e7ba66567ec91a58",
	"guardian_import":        "054ff53e768777589e6c16d45642c99de888c917109aba5ff1dc998367604734",
	"guardian_receive":       "abb9de6b57e73a1193f5e211a4b904012b146d55e0a95e5282b58fda9fcfb9d3",
	"guardian_remove":        "39b63ea3f51593ffa5974ca72e12bcb6f07d1828a3dbde75aa3d1e5bdc101ac1",
	"guardian_send":          "5811387e6520b8263960eae454dd5b38b397d20de396ffb32fdb09c56cd6743c",
	"host_guardians":         "dbd3b0573ea77b651f25d0f6dc0528c9be647ce9f71231f122d1bcf6b398aa81",
	"vm_tpm_grant_host":      "898478c63cb52d589a52444ef40d418aafc5596785cf39986071299b95203bff",
	"vm_tpm_status":          "f656b1c6d04c3986c4b77f5d83ae4b4ff79039c514d269222064946caebd5f85",
}
