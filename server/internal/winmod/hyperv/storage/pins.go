package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "d4237bffd9a67c252d5af5574955e9f29bb19a753679a85729a3649d45c18b60",
	"vhd_convert":    "fd0a56b9dc0b136b6c50c3b9846c6decb78fd6af1514ab622fa1f801fcc152b6",
	"vhd_copy":       "521216890841f7fb7100a13c0144c18c3a8bde1d2c41944516ebcce900876438",
	"vhd_create":     "c18e57a2c375e15e55c2b1d3cdaeec5909997307d24ed20c9ac89bb821fa0b6f",
	"vhd_delete":     "8b26a98d29f9aaf969e915f92c79012a3c87536ceba52986869b6b9fda9d6482",
	"vhd_expand":     "e448ef7f9445701afd528876f7397f79cfe7245db85d9284d1a7134d402cfd1e",
	"vhd_get":        "e233ad571ac1e0e29f2f38d2e85f6b48fc5dad66b7792e39d70ae35aca6ec43e",
	"vhd_list":       "779ebd18bc2d8309e23d810db41570a490d1691d1d0f5e008fe08921f5c531e2",
	"vhd_merge":      "2b3946556674fc8661352c0ed7ac88ccf11e6ea1d2cac580e50a0ecef14942b6",
	"vhd_shrink":     "ac7a55cfe2f588f1ac1689fd46b21f7f7aaca01dc28a81c22fe3f0ac2def6c4b",
	"vm_disk_attach": "be18a38263df3b76adbef7f415256a8ec36684f1226cca9fbc68c37c18d11e67",
	"vm_disk_detach": "bdf4c7531b69d407cc7c0cf73c52f4923128b1b0467e34b2fbd8c5fceee7f6fa",
	"vm_dvd_set":     "82b8f23aecdcce87f905af4d108c3c21b6fe55fb0c93931c8238cb7a6dd47c4a",
}
