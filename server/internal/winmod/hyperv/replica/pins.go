package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "b82bf249ed57bbe50488ed74c3fbf5e69029bdee04bcfdf3dfd7d76893478e47",
	"replica_enable":           "3ebe0e85cd6a4d258ef1257ff2459c8081396183db105ce6ab0f1069c15349e9",
	"replica_failover_planned": "54a727f6cf0817fd024ae697ccab7129f6cc46e551f7195374840b26e8fb47cc",
	"replica_failover_test":    "3f3871b1b629c67dfe9d154b1086e8d786f7c32610dadc69e8c9e1f5f803e264",
	"replica_remove":           "59df7e3ff1911215d6c250052635b3582d3c9257657af47ad6fbc636be44229f",
	"replica_reverse":          "ac85dc0ed957ae0f6f097b12d81b67a7cc8ae93da207ba83cccc9075cf0d2c27",
	"replica_status":           "5f8ca3fe4fad57a5d791d8ebd976b42595bc5d8eceb22718d492290a30f57eb5",
}
