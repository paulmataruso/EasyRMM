package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "eee9dd0916fa3c6edc6c9579bcbbb2c860119d610f14f16023d46a52d947636c",
	"switch_external_create": "988800ea3d9003efe8de4e225ea3a478a97885d9948400953397feda928bc0a2",
	"switch_external_remove": "b92a227e5242f6d774fa1a1c0f3730848a8f5af144e6068fc73bd524864f3e3a",
	"switch_external_set":    "49e60127e9e3622335b21526ca0604577543261aea2f030ca542af1068c10e11",
	"switch_list":            "30a37887e3ca043072e3c6a810247ab07da705e95a7013b7916342e6737288d2",
	"switch_remove":          "b10af23897ce819a628465962213dda92705eb85a32d273cca6279d3a71c999e",
	"switch_set":             "97527e9777c20a2e96caca5c626921430336655b0c539a428763e754fea51301",
	"vm_nic_add":             "97db1ce4d07e27331b329c19da5a17a121b7e1b94293565a6475c79f0fccb873",
	"vm_nic_remove":          "0639cd291b9ff45fcc2dfb1cb3bd6406772ec41112bb3f48c5343954486c42d6",
	"vm_nic_set":             "8f77a70a4ba695fbe3023baa744b3c4a995579acc4bebb0277856cef12fca75f",
}
