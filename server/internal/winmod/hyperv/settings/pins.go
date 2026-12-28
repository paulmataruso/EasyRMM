package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "2861a99a359a06d9300a31b5eb1fb317ca9ed0136ff686247c747f866ebad4f6",
	"vm_metering_set":    "9981bd678a2d9fe06aa1755590b3fd3f18f76407cad89982757b6fc5d1d46c94",
	"vm_set_firmware":    "809f5d329306bd1f9246fc911ac48e7e1f4de5e2fe33a0e464ee3267316b533a",
	"vm_set_general":     "d5d753776c85be659d3442620ebd20745325192c9106937cc927f5b389c3b620",
	"vm_set_memory":      "a192062923a8242cd147f85a1d3e1ed34919ac76474538f15c050c7ca5f2646f",
	"vm_set_processor":   "612cb182e95e941b80f76d5152fb95f7147437022c136ee63b34f7739a3ccb02",
	"vm_tpm_disable":     "c530c2034a6d007dcecd404b8924e2d4d9e7811251b6ab5fd0842a2726085619",
	"vm_tpm_enable":      "f2ba729e2fb7c3916752dc1a03691641195d2830397d62ce91ad987500aa82cc",
	"vm_upgrade_version": "9da84b5e3680c2770d0d00046fd348a3643f45e6d2917d347bb585ec1fb25ea7",
}
