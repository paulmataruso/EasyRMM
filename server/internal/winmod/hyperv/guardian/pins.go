package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "84f5616565979f7b49001a59d7d733e0b1d703a770a86c4bdc33343cd23ab6c5",
	"guardian_import":        "2135b877276913d94296d719397e7de98dacfcb9f4ed590877524360724d263d",
	"guardian_receive":       "8c9955d290a38a1d97206e97e773da53a7353475bdefe875694a804be8934432",
	"guardian_remove":        "dbb1c0665edf11b529d4d4f2cd57057ad76c034389ad7168a660ff2149de8bb0",
	"guardian_send":          "8a3897e975ac9992e46c5e0d54e568a8d27e776985b11fcb5918ebe84df5f412",
	"host_guardians":         "2c96f7e1c337c2af3a94365c20014a0dacb4641f6a96adbba7af27afe53cdf58",
	"vm_tpm_grant_host":      "bff359f3a35be62964df5b61fb0ebc40c68716fe2c7cb708c3244b6261ea5247",
	"vm_tpm_status":          "3031c78462b077487e9b50e261ff30873835ede60bd619fb2eef6b7d54a1df0c",
}
