package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":          "ee816980009a79ad36d1cb7fcfd3909dbd6e38959d3688a03d8981efabc1fdb6",
	"vm_pause":           "0b5010597b998888923a8ba27c840afce7298f7167e44d4a0e153da84da09f4f",
	"vm_remove_old_copy": "a2980782d5b7abc85530e39e462a0df3e6506b793e99aa2b53e228ffabcf537f",
	"vm_reset":           "ceb2ccab6eb6d068584b43af900218a4631f2aea0a54e1ba934f3801724e2456",
	"vm_restart":         "de7c0527fcf205c3273cc1a1a0c21298d2accfd602caef102c5ab91da334b4db",
	"vm_resume":          "eddd3afc49ac0bec9f7aec136367d8edc7c038ea494da28e89c8404519d30d48",
	"vm_save":            "20d847d6f598d3592e19567678c8c5cf9c38392f03745a9129f5bf87f2a03ff0",
	"vm_shutdown":        "c919ce3452177096a9e632c9e12cc458b2bc39975a3aa8e580dc69e30a9a307e",
	"vm_start":           "5576de0ffd8d1fca26b0e8c35ffb6d94a239b6dc045b61057b1f6e25f2abf97c",
	"vm_turn_off":        "fcfc6bc3494ce757cd1f35f807ed738dee8bafbc31fdcad953066fa6e0615407",
}
