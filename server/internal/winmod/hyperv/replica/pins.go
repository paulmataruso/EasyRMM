package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "e753f13c7e0dfe59595029a7788210a74d3f6d88941032864ab4fd5b5bc5cc9b",
	"replica_enable":             "0e25241723b20aef9a3a116ff51cc27f68ee11d06a97c03dbaca3af957422189",
	"replica_failover_complete":  "aeb7f5c8ad8b7b1eb7adb76b2d3ccc9c3d74979415e97f4a398c4f5dfe6ef2e9",
	"replica_failover_planned":   "8145a74f52c8010aa9278d719665fb4c35b937806a81e8b2c66daacf0743fb0c",
	"replica_failover_rollback":  "547e9e0f6bb2c1ed030fe86e92697c16ceb09c9627d20ff218a3ebe421af1407",
	"replica_failover_test":      "2c576684d290b42f2c93c8f809c1219d42a9f2f6dcfba862f503969a19d83dfc",
	"replica_failover_unplanned": "10725e26f72a4e6656f27bc383df21031d013bc1b6d39f1ff6602c638bc786e4",
	"replica_recovery_points":    "e35633a63496fd39ca8447a2bca06d87ca0e6bf70f0c60f01c83fd2006828813",
	"replica_remove":             "a28dce589285dafabf84899aa76c101ccd184a51aceda4a1fb5048bcb2a34f6b",
	"replica_resume":             "9d73dbb186a91c50df3e2d10a75081ebde3af6520cb97d201f5a0b43154d8add",
	"replica_resync":             "eaa985faa8cb3dfee973b2f5b933d8aace5abf35f174bf0d913c09e905f6561a",
	"replica_reverse":            "abaa53a14e139040631cc4c0f443c49c896eb3d03f87072dd11a19fb79248c6d",
	"replica_status":             "358bc544e6dc527ae29217cf3b78ddbc3d16b09312a5815116b2542072640bf1",
	"replica_suspend":            "25ad77e518889b3502c19f4ad397ccc265087bccfc1425620c3c473034a3c1d8",
}
