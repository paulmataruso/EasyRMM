package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "74fc5e07f60c4c33653fe740c72ccd442c6a3f5f5cda0026011af608d960f303",
	"import_check":       "af9ab23ada13baa9e8768958d6d7e1a7dc2765ce602f60a4a9e4305a1e3d0865",
	"import_share_check": "9bcb087c7527fe4baa6c886b7b7eec88660f3e48fafa2baf9d184e626e295dc3",
	"iso_attach":         "f15a043c26b70db8b00c10b41a16c6e2d4b88957e2e26cbd60bb4bf92336c5d6",
	"iso_delete":         "915ce1fc7f486d886e733f23f97a4ff2656c9e7a8694689b5d8561b2a6e96db2",
	"iso_eject":          "168274e1d71ce1ae145ee9d24239c53fdeaebea56fcf2b774a4496a85d319ef3",
	"iso_fetch":          "0a1af83df53d8fec6cb6bc9156cfa7103a82e0e1e9d3e9529f4e1c77eeeac93b",
	"iso_list":           "dc1ff5ce6f29d164e8b5f22c12acd7f054845b31bc233894785b0c56b945c878",
	"vhd_move":           "6983ca478016177225138d8084c233ede2033ea95911293454be7aa89afe69fe",
	"vm_export":          "83d7486ff578f3717fb6da987151b0a93f49282114529efa937fab1e7f2a0f66",
	"vm_export_share":    "6f7727d34b3df3eacefcb9339652795094643fe8da4ab05732ac87cf88c66671",
	"vm_import":          "c1932ad3e73dcfea4aa2500776d0d50ca6f4666812e4ceab2aa6d734e3cb79fd",
	"vm_move_storage":    "1456e916c2c0553f4cf294d00a24bf0cb97ae175ff4d0df221be09d2525ca19a",
}
