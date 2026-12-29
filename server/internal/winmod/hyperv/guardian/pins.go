package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "a5bc7448b8e32ef3a7db038f0c869ed58bc2047949ef1f60fd0ec3785a37c52f",
	"guardian_import":        "0e28c429b70683a95a6dfb0b15df24d93c2c579d23b1eea3d6df654910d44de1",
	"guardian_receive":       "0e3e1403c4f93d8d9d098d1162a333a5286b9cffd4140e32914ec7b1506f178f",
	"guardian_remove":        "e812e220e31a382ebb8856cbe242707014a2cbaea4ee1772f729a056863ee5ce",
	"guardian_send":          "922d24b5c5f69bab70bbe0f02cfd3d279b87d24bdb84811ada798395b1d37b9e",
	"host_guardians":         "e3a454d272ad00529dd92d3ac492f8f635b227e18bc2f160674e75ebff99ed94",
	"vm_tpm_grant_host":      "477e227edab7a652e5385de8997e9a822394bfa42a7abe77205bf2225ac4e551",
	"vm_tpm_status":          "a8700008ea707534dd54f9dd153cde121ff6a4f424f8f3a39a649c21b7692ffd",
}
