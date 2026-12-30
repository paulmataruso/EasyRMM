package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "f00e1e7b34a10530d4c8a142d58a0f4a40e277afe20d2ab6ba63175c7d1b4937",
	"guardian_import":        "be7a0330cf95b1600d01f7233e2769f52bb2d8a3d68c0713fed674a2cf21f95d",
	"guardian_receive":       "faafc8780494fc1d4537df5af1ccec52273ed7353caa5971947cab4448fc232f",
	"guardian_remove":        "e4f5991ad145aded56fb9efe000c63b4c63f2986c53ad9a688462ad98a8af0c9",
	"guardian_send":          "8fde1297914e42576a36edd89bf9dc3e9e73fe8ac5364f17e45fd41de3f4d37a",
	"host_guardians":         "8ff6168e92b38b7dd96d840b777ca18385c5e52f336216d2c9d4f349b97f1d29",
	"vm_tpm_grant_host":      "2544aa4126f492edec888be5341de34044296c7869f277d0a5ddc4c977a3494c",
	"vm_tpm_status":          "5aa2d1bf8619e38b8185340e7b7b6ffc9ef3f8a9ab5568bd95a5be0478408f7c",
}
