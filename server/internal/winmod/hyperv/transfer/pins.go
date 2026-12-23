package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export": "62986787ce45895ef11a0b635c0ad59cfcb7f28bbc5e015ab95745815a3704b4",
	"import_check":      "e05df17cede764a77a2c75778b9647c7279d8b9e2466daec55626287976b3c2a",
	"iso_attach":        "da1e0050044d12c78006e0bd2fcd4278209954516f036fe187b118c86cf00c4d",
	"iso_delete":        "5f420f0d17ec5d7a936122957d193faa26e81842d8ed961ab416ad2b3ca3bfa8",
	"iso_eject":         "29866366a6de261427355733db2fbce2cd9af823c3cff41523b69d2207fab0df",
	"iso_fetch":         "103e39bf1fbea649389480a6f36d6b02c78f98bf399fac5880ac25383d9e3546",
	"iso_list":          "8f948bdcdd01958046608d5ae21f0f462a837d5a386900679f7a38bf1386ca58",
	"vm_export":         "5e92c848f8e10fe0c4c7c4adc12de821074eb614cc907fef74da388921fa7036",
	"vm_import":         "cd8ab761c56c72b9949d50ea61ab18d654821bc01326e159fda8b7bd298aaa51",
	"vm_move_storage":   "a2c8cc847bcb4fd8a49e16ee501aa0469528a18ccdaa6f8c34a72984e59dfa29",
}
