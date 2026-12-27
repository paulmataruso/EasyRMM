package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "087fb9a445e1ea1277d2a81f851d1a54e2ebd69f1ac2a0ddf578951e3b19bc1d",
	"replica_enable":             "cc5c0a678b569675c43a583b2b4dce9a26d4750566787cc073a0df27e95ee8ee",
	"replica_failover_complete":  "fc79dfb2d05e1f9fbd165e128542f895f7fec9a0b309c814f19263a4d25a8f94",
	"replica_failover_planned":   "ba723ef13b9f389b06fd8f7c57dcf4a7472d9369669faece63419df30ae4783c",
	"replica_failover_rollback":  "25883056a24abba26f7bb161887c3735b061247fbefe072820a858b645871271",
	"replica_failover_test":      "a72af5cef90f8a58542ed3f9546720bc88f1b245634e82cc2a2e40baafaa172f",
	"replica_failover_unplanned": "5bc63a1d95b96a2a475cc93c7e9ee2785b3f6c824a3632c06ebc13481a007b74",
	"replica_recovery_points":    "7280077a67c00cae41b613c9b816b8d55c70b27957a569fd757a961cdcae79dc",
	"replica_remove":             "d5f60252de01dbefb5bba44dd39fb1e5d9a2a1d75075ea88499b455c588f14b9",
	"replica_resume":             "12b1e347da8477a747f3c67add406f4d6f9677b360b70ddf241978563d7cb1e8",
	"replica_resync":             "bcfac2ee2808084829a121b628a03ab9328ff849a313774041eef966eb996845",
	"replica_reverse":            "b6b3fe9eda32f5ccd484f241c5444db98e74cf0b2a5fe03777b41ba4bfb13710",
	"replica_status":             "679aeaa7af07243423771a4719db75fe3db61989502495f467995d22c6deaa66",
	"replica_suspend":            "c80b3351fb28f4d92e7acc4587a1f4c63f8d92ca3fc8b86323740ab6c72740c6",
}
