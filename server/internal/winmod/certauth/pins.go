package certauth

// pins are the SHA-256 of each action's assembled script (see Script).
var pins = map[string]string{
	"activity":               "6c0b586883b403b103d21a0b243faafff12988a03057da46b49a07a2bb4d08c5",
	"ca_certificate":         "7323fab34eb6f6de5b4db0469868a134360b5d5f069cb657932d1b3642eb819c",
	"ca_findings":            "b8bec69af0e0625ba0e002511bd9e4563c0cfb217aafb868ed6d68f82de26c3f",
	"certificate_revoke":     "e0d07232b522bc2e10e720227e9450417886e062dfd0dc2cc7fc57a03e3218df",
	"certificate_unrevoke":   "71a5b07890ca26550ab333c84f39f691b914a15c4a3ebdec810804c957fb0cc0",
	"crl_publish":            "1f994fb32e3be33c526f7d1a1370bc4589319df6ce2d7f02793354522177d70f",
	"crl_status":             "91926e340f5f0600a0a47e71466423ef49049cb314654daab839b1d178476418",
	"request_approve":        "0dd27b8ea9bec8774b3d484d0b2234859429e31114c7fbfa2aaa7a5b1d0e7b3f",
	"request_deny":           "aa09e15f17d7340e8f31095caa724b0d5254c415495d9a01a20fbc1457488118",
	"request_get":            "ca63676d8bbddbd8af9fa7d9f3d7f747a5058d38e9a226be16314a94969cd7e8",
	"requests_list":          "ae497b19b25b3b8013cf0c6a4ceb03e439eb9f9a509a80f469619004c1663f58",
	"requests_pending":       "4f97b85a5f1be4033b48edf76e6c7c670d6cfc07c7c7d20e0d18e9f250b08d09",
	"status":                 "20aee2f468e3d34ef264937021f4e7d008112603ac14a517b329d8be5e3699cb",
	"template_available":     "dcb43aa40351fa03c8f9c1706a7dd2b68f5c0235d6bb3ba3679f6c201f2532ba",
	"template_list":          "01f1b0b0c5d18d80210d0cb0fe9fe10bb4666883acba65aabf95b35d3eb6a13e",
	"template_publish":       "00dd8f3c4d30943f4c21ced959b035d9b6197ee607922d694fcdf170f454eee8",
	"template_publish_risky": "35048e803e91f27fc1f7af70ce7833affa6fc61e9b84c82d9d387b400054a5a0",
	"template_unpublish":     "9616195b6324884c4b41f231e3d29e862eb5d67ea5a003b033d976a27471eb9d",
}
