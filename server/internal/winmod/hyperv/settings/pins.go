package settings

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_integration_set": "5a4b68e00fce0a6b6e90cd14796de386b27b2427320c106c350fcd02559dbc1b",
	"vm_metering_set":    "51d863bb0d3f88df887a79fa093d42d86dd459bbb937374b71d3af19a54da414",
	"vm_set_firmware":    "f6e67cfc82792814363e9a470ce78df093c6b2800179b7ea867970c624de5dd0",
	"vm_set_general":     "3337b54fb0516b89670700f4fb37c4f15c0ec0dc0d982f175ce369d8831e968c",
	"vm_set_memory":      "c7ed40b0cacbafd8763e3d086eeab6feb898025d52f079c3b9b9797c3f1d5cec",
	"vm_set_processor":   "ded2fe72498f6a893a6fe5be00f1568fb7d570c71bea9c1ec51da7183bd238dc",
	"vm_tpm_disable":     "4f0399e2196076f4a73471257ba382fd6b194f41794b7e40ced9b255d4c5346b",
	"vm_tpm_enable":      "52c64c71f1fd68b2d4b5f38958f98213252dbf1111c60806575e460877391250",
	"vm_upgrade_version": "ea34bdf85f2333c262c4627273316ac9fed0d5ee7bdc1a34853c9d1787180dbe",
}
