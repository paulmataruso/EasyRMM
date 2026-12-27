package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "e880f80d1d7a34e20b47e16f1b5ce20c88183f24188b11f670e0a08639c5c9ef",
	"switch_external_create": "0df38ec214e3b0c8cd7cfbb2408e509d023676f2f84d733be61161290950a17a",
	"switch_external_remove": "d5a15f02bd38ab82e13afbde4f19e906ac5f8d5905ce20ade7f010a2df1ba99c",
	"switch_external_set":    "2edebe3a505f17983428e5cb5bb9995eaf1b117d8a1101db7e91eabeb635d0d9",
	"switch_list":            "48d7a9af8ad7e33413745b274d777dc5ad80fd6331093ab144f966cf295c9c90",
	"switch_remove":          "6e557deab9632835cbf816b4c00a37d804f7ad5b1c34befab05aa58edc7bd6ec",
	"switch_set":             "7fbbf9dc8789a2186c5d50ee543d618abad34f633c587abb9994e789528db4b9",
	"vm_nic_add":             "a8531dfafe7d5a800735469b860f2c91bbfd96f9918b3e456b626bda180fb579",
	"vm_nic_remove":          "cf5ebf4344e4631695c30258e8fd92e62cd4fde33e83b23f4ee225e6ed298672",
	"vm_nic_set":             "2cdb8cfff8d01a72fc47b4301c654c13509340754ef2390b42029ae1bcf100e5",
}
