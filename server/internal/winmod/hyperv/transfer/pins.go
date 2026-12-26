package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export": "f15c6f7b787dfad43d29c913e5de1c36bd9f580788ae81d5b186166d22f07bfe",
	"import_check":      "cfc980ff16fedb77e6fc6e1c0000c6b1c455024d92d0efd4d3c6f2feb514714c",
	"iso_attach":        "e5c8802115992238d51f67fe21895e30f08cf124615d75c2201669345f993f87",
	"iso_delete":        "f2e7dc9e81117ca8da6afef7dedfc3ee9b49c42dc569b01a650c7cb40e8ba9cd",
	"iso_eject":         "4ba8753b70e8c1080e32942d94131bea873221360cf9fcdfc392b2b59c10ad54",
	"iso_fetch":         "a6ee5768c435046bca1b29358c40dc2af284bc5eb99d8b2c8af3540d164a057b",
	"iso_list":          "e486aa37aa710eed77c5dcc644a55b810acb49efdbbd8ae45e99a3aa71eb2355",
	"vhd_move":          "4bc875db0e1cf67daacec8a9c8b9562ca4bea1a24d023d62e5070087f4c98e39",
	"vm_export":         "b120750bc593bfa4ead9eb5829e70235bdaffd6e92db226ef14f810bfc5a269b",
	"vm_import":         "eb4be7e2e4035207b9e9558c5b11bab588cde38c9b92b1dd1e39d74dcf141a29",
	"vm_move_storage":   "f36005d234203c35828000152df9e0985a68790beaf9eb33af1d919c41639226",
}
