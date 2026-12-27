package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "4105c0ff9c55134e757b1296048edb3a5e24ff301bd39455c359555a4a5c6a39",
	"guardian_import":        "6db1c09a673bda9fc5feab7476d3c8f085c868114d0fa5a4bc5d3b71d562433d",
	"guardian_receive":       "458cb402cd549a53d602e630b650c29c3fe4b427ebba7a404147f4a76247c0cb",
	"guardian_remove":        "70a14da0fcfdec73d0f1a2c22023ada646b481a22116d0192d26f5baec7fc127",
	"guardian_send":          "9745e1f216d2492c53034a55146995cdb21694ec70854bb42d5a01344c99ebc3",
	"host_guardians":         "dc0e111817b9a28d7a6c8cc5d8b60d25fddb9fbe24aebc4f4981ee63a15ffea5",
	"vm_tpm_grant_host":      "04cf13d4113c9d9a75c4a3cb2ee8c976917568d8747f59d770e08b77fdede330",
	"vm_tpm_status":          "38d0b6c18ab0184c34cb6f2e2d9b03f5b456dd5b0cf60b0a8c24a339bb2dae2c",
}
