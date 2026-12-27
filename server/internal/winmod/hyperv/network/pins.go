package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "c0f6c579cb819c5f9cf4fba1a12b53460fb9a30e336eff62a8bdf4ffbb317676",
	"switch_external_create": "63f7e1171338eb4a4680889360520075bc7ccc071373574d4c994fab3cb01932",
	"switch_external_remove": "379007d5255e278441d76150135ff393dbc0e8aeb5cadb62ea7e1376f0659ca1",
	"switch_external_set":    "f6ff33b7e44a6f424bfa28ff41768364ec3c37e7ce96473e0cf8b5ea21ea9b82",
	"switch_list":            "0d87dc202a6cdc8fb6c64a2c49fa51cbe9829097e76e83c10837bcc5d782f8d6",
	"switch_remove":          "f4bfa9815f85b75083e1e546b9037cf106b51c78ebea363199863adac91e771a",
	"switch_set":             "33ce9d23ea58a7c7ce14ed12844cd8ad5ac860fe5b86829f2109ea84824b1ee6",
	"vm_nic_add":             "06c1d3f19189ad246f5cac1209f29cfbcc27629290fad07020a3b7c3b5c63440",
	"vm_nic_remove":          "b6537729de131d2d4baf8d4ae5b98cd37f7f6b4740ca1dab974bbde76e95503f",
	"vm_nic_set":             "7404c20ecc4d354521bef2b5cfe4d22d876d235134a8d14e85253a8b112cdd9c",
}
