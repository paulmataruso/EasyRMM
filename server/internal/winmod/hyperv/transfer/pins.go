package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "d43256df7e71f470d92eb9fa6f4a609ecc6163db189b6c34e002e4a065a5aaf4",
	"import_check":       "fcf9db07b3720e90cc3c442e646009f5bc13fbed2eca621779a2498fb936895e",
	"import_share_check": "be1c809f5cd803aa050a3c8f607a48a2b2493042b9bb0a594731037bbb04e3b8",
	"iso_attach":         "2d1af7c13307d8dad5d8bab46359c41dc582f9ed837d55499b64d41d8da99261",
	"iso_delete":         "d3b9c0bf9072bdc036d7b3468d57b2469a25239263d4020b4521a8c25f2130f9",
	"iso_eject":          "3c15484704b94a44de7e2e63130e7efdffafec41020bf2a3f2cf55b12bfe3a6c",
	"iso_fetch":          "b31b987526cf0d94ca81deef4ae28a550b5d40206accd3cb746fe4dc64cbeb18",
	"iso_list":           "935dfab764ab8c942a96952f8d04735763aadc140e90d6f8cc7eacea03e046b2",
	"vhd_move":           "7be1e5e59985d8539b3f5fe88dbe802642914a11fefc3800ec3d4e0d09ddae0a",
	"vm_export":          "4739fae8863626d8b6ebe200051a3e701443f24791e1b6da7ba538c60dea22cb",
	"vm_export_share":    "60abfdc3e1e290abe6e1f3fe34a279ba776708d9a6e4d4904a7c373f58f02052",
	"vm_import":          "5d2c1a8c8db6d071e8d6d223d3e9c878c98c9409ea0d8fd2fc5f650784594dd4",
	"vm_move_storage":    "fe7a2b9aa550330e9a8ee49b14e5a6190c5c3cc4c6b3ed2f4da423d05e113599",
}
