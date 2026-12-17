package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export": "0582321a9af0d7fffa4823deda82d7ac3be308a2bbd9cdb422903b2657f0e8e5",
	"import_check":      "dfca2e001a0246073eb09eaf68e516d4ae1180f42b097ac4e9df8adbc3fd50b2",
	"iso_attach":        "6ab92598359dc98c35078cb6e7a31285fea40431f0594cf7848321970c986261",
	"iso_delete":        "e95d9ab909ef71b869a13b086db97d72f50456326b07b339f063ea516f568ef3",
	"iso_eject":         "62085a70d9d9801d28fafd12032369b8e0169179b15b0c0bfadf73522bfac3ce",
	"iso_fetch":         "e15af95349a7de454eb18508c7ebe6e78fd2a8680a90160e53f5cd715c7b6525",
	"iso_list":          "9ac735ca8cbc08fac7124021088f9a88647beb8f0ce7a3d213aa0f121588dd8f",
	"vm_export":         "1cc1279a92698bbd70874a415acf4a92bb5b3bef188765779bdff85cc6dc6884",
	"vm_import":         "1b940d19b336b259bd7b34b440c7e2b30204bd7d050f59cf94c7a6ba9f9db60a",
	"vm_move_storage":   "c25827337c9f0304178c902b3eb4d7bcbb7aa75c6cd78a51f271bbe6038f5468",
}
